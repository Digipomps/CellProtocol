// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@_spi(Testing) @testable import CellBase
import Foundation

#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

final class CellOwningResolverTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousGlobalTypedCellUtility: TypedCellProtocol?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousGlobalTypedCellUtility = CellBase.typedCellUtility
        CellBase.defaultIdentityVault = EphemeralIdentityVault()
        // The process default is deliberately neither of the resolvers under
        // test: a Cell must learn its resolver from the resolver itself.
        CellBase.defaultCellResolver = CellResolver.sharedInstance
        CellBase.typedCellUtility = nil
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.typedCellUtility = previousGlobalTypedCellUtility
        super.tearDown()
    }

    // MARK: owningResolver

    func testTwoResolversEachGiveCreatedCellsTheirOwnResolver() async throws {
        let first = CellResolver.makeIsolatedForTesting()
        let second = CellResolver.makeIsolatedForTesting()
        let requester = try await makeRequester("owning-resolver-create")

        for scope in [CellUsageScope.template, .scaffoldUnique] {
            let name = "OwningResolverProbe-\(scope)-\(UUID().uuidString)"
            for resolver in [first, second] {
                try await resolver.addCellResolve(
                    name: name,
                    cellScope: scope,
                    identityDomain: "owning-resolver-create",
                    type: OwningResolverProbeCell.self
                )
            }
            let fromFirst = try await probe(named: name, in: first, requester: requester)
            let fromSecond = try await probe(named: name, in: second, requester: requester)

            XCTAssertFalse(fromFirst === fromSecond)
            assertProbe(fromFirst, isOwnedBy: first, notBy: second)
            assertProbe(fromSecond, isOwnedBy: second, notBy: first)
        }
    }

    func testTwoResolversEachGiveLoadedCellsTheirOwnResolver() async throws {
        let first = CellResolver.makeIsolatedForTesting()
        let second = CellResolver.makeIsolatedForTesting()
        let owner = try await makeRequester("owning-resolver-load")
        let typeName = String(describing: OwningResolverProbeCell.self)

        var loaded = [OwningResolverProbeCell]()
        for resolver in [first, second] {
            let stored = await OwningResolverProbeCell(owner: owner)
            stored.cellScope = .scaffoldUnique
            stored.persistancy = .persistant
            XCTAssertNil(stored.owningResolver, "A Cell built outside a resolver has none")

            let storage = OwningResolverTestStorage()
            try storage.storeCell(cellName: typeName, cell: stored, uuid: stored.uuid)
            let utility = TypedCellUtility(storage: storage)
            try utility.register(name: typeName, type: OwningResolverProbeCell.self)
            resolver.tcUtility = utility

            let emit = try await resolver.loadTypedEmitCell(with: stored.uuid, requester: owner)
            let cell = try XCTUnwrap(emit as? OwningResolverProbeCell)
            XCTAssertFalse(cell === stored, "The Cell must come from storage")
            XCTAssertEqual(cell.uuid, stored.uuid)
            loaded.append(cell)
        }

        assertProbe(loaded[0], isOwnedBy: first, notBy: second)
        assertProbe(loaded[1], isOwnedBy: second, notBy: first)
    }

    func testRegisteringAnInstanceBindsItOnceAndTheFirstResolverKeepsIt() async throws {
        let first = CellResolver.makeIsolatedForTesting()
        let second = CellResolver.makeIsolatedForTesting()
        let owner = try await makeRequester("owning-resolver-register")
        let cell = await GeneralCell(owner: owner)
        XCTAssertNil(cell.owningResolver)

        let name = "OwningResolverRegistered-\(UUID().uuidString)"
        try await first.registerNamedEmitCell(name: name, emitCell: cell, scope: .scaffoldUnique, identity: owner)
        XCTAssertTrue(cell.owningResolver === first)

        try await second.registerNamedEmitCell(name: name, emitCell: cell, scope: .scaffoldUnique, identity: owner)
        XCTAssertTrue(cell.owningResolver === first)
    }

    func testOwningResolverIsNotPersisted() async throws {
        let resolver = CellResolver.makeIsolatedForTesting()
        let owner = try await makeRequester("owning-resolver-coding")
        let name = "OwningResolverCoding-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "owning-resolver-coding",
            type: GeneralCell.self
        )
        let emit = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: owner)
        let cell = try XCTUnwrap(emit as? GeneralCell)
        XCTAssertTrue(cell.owningResolver === resolver)

        let decoded = try JSONDecoder().decode(GeneralCell.self, from: JSONEncoder().encode(cell))
        XCTAssertNil(decoded.owningResolver)
    }

    // MARK: requireSigningOwner(in:)

    func testRequireSigningOwnerReturnsTheVaultIdentityThatCanSign() async throws {
        let vault = EphemeralIdentityVault()
        let created = await vault.identity(for: "signing-owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(created)
        let cell = await GeneralCell(owner: owner)

        // The process default must play no part.
        CellBase.defaultIdentityVault = nil

        let signingOwner = try await cell.requireSigningOwner(in: vault)
        XCTAssertEqual(signingOwner.uuid, owner.uuid)
        XCTAssertEqual(signingOwner.signingPublicKeyFingerprint, owner.signingPublicKeyFingerprint)

        let message = Data("signed by the cell owner".utf8)
        let produced = try await signingOwner.sign(data: message)
        let signature = try XCTUnwrap(produced)
        XCTAssertTrue(IdentityPublicKeySignatureVerifier.verify(
            signature: signature,
            messageData: message,
            identity: cell.storedOwnerIdentity
        ))
    }

    func testRequireSigningOwnerRefusesAnOwnerTheVaultDoesNotHold() async throws {
        // Ephemeral vaults number their identities, so the owner is the
        // second identity of its vault and the other vault holds only a first.
        let ownerVault = EphemeralIdentityVault()
        _ = await ownerVault.identity(for: "someone-else", makeNewIfNotFound: true)
        let created = await ownerVault.identity(for: "signing-owner", makeNewIfNotFound: true)
        let cell = await GeneralCell(owner: try XCTUnwrap(created))
        // The owner's own vault is the process default; the vault that is
        // asked is the only one that counts.
        CellBase.defaultIdentityVault = ownerVault

        let otherVault = EphemeralIdentityVault()
        let unrelated = await otherVault.identity(for: "someone-else", makeNewIfNotFound: true)
        XCTAssertNotEqual(unrelated?.uuid, cell.storedOwnerIdentity.uuid)

        await assertRefusal(.ownerNotInVault) {
            _ = try await cell.requireSigningOwner(in: otherVault)
        }
    }

    func testRequireSigningOwnerRefusesAnotherKeyUnderTheOwnerUUID() async throws {
        let ownerVault = EphemeralIdentityVault()
        let created = await ownerVault.identity(for: "signing-owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(created)
        let cell = await GeneralCell(owner: owner)

        // Same UUID, a key of the impostor vault's own, and it can sign with it.
        let impostorVault = OwningResolverTestVault(mode: .signsWithHeldKey)
        await impostorVault.hold(uuid: owner.uuid, publicKey: nil)

        await assertRefusal(.ownerKeyMismatch) {
            _ = try await cell.requireSigningOwner(in: impostorVault)
        }
    }

    func testRequireSigningOwnerRefusesAnOwnerTheVaultCannotProveControlOf() async throws {
        let ownerVault = EphemeralIdentityVault()
        let created = await ownerVault.identity(for: "signing-owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(created)
        let ownerKey = try XCTUnwrap(owner.publicSecureKey?.compressedKey)
        let cell = await GeneralCell(owner: owner)
        CellBase.defaultIdentityVault = ownerVault

        // Each vault lists the owner with the owner's real public key, but
        // none of them holds the private key behind it.
        for mode in [OwningResolverTestVault.Mode.refusesToSign, .signsWithAnotherKey] {
            let vault = OwningResolverTestVault(mode: mode)
            await vault.hold(uuid: owner.uuid, publicKey: ownerKey)
            await assertRefusal(.ownerControlUnproven, "\(mode)") {
                _ = try await cell.requireSigningOwner(in: vault)
            }
            let signAttempts = await vault.signAttempts
            XCTAssertEqual(signAttempts, 1, "The refusal must come from a failed proof (\(mode))")
        }
    }

    func testRequireSigningOwnerRefusesAnIdentityHomedInAnotherVault() async throws {
        let ownerVault = EphemeralIdentityVault()
        let created = await ownerVault.identity(for: "signing-owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(created)
        let cell = await GeneralCell(owner: owner)

        // A vault that hands out the real, signing-capable identity of
        // another vault does not thereby control it.
        let relay = OwningResolverRelayVault(identity: owner)
        await assertRefusal(.ownerVaultMismatch) {
            _ = try await cell.requireSigningOwner(in: relay)
        }
    }

    func testRequireSigningOwnerRefusesAStoredOwnerWithoutASigningKey() async throws {
        let vault = EphemeralIdentityVault()
        let keyless = Identity(UUID().uuidString, displayName: "keyless", identityVault: nil)
        let cell = await GeneralCell(owner: keyless)

        await assertRefusal(.ownerKeyMissing) {
            _ = try await cell.requireSigningOwner(in: vault)
        }
    }

    // MARK: Helpers

    private func makeRequester(_ context: String) async throws -> Identity {
        let identity = await CellBase.defaultIdentityVault?.identity(for: context, makeNewIfNotFound: true)
        return try XCTUnwrap(identity)
    }

    private func probe(
        named name: String,
        in resolver: CellResolver,
        requester: Identity
    ) async throws -> OwningResolverProbeCell {
        let emit = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: requester)
        return try XCTUnwrap(emit as? OwningResolverProbeCell)
    }

    private func assertProbe(
        _ cell: OwningResolverProbeCell,
        isOwnedBy expected: CellResolver,
        notBy other: CellResolver,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(cell.owningResolver === expected, file: file, line: line)
        XCTAssertFalse(cell.owningResolver === other, file: file, line: line)
        XCTAssertTrue(
            cell.resolverSeenInInitializer === expected,
            "The resolver must be known inside the initialiser",
            file: file,
            line: line
        )
        XCTAssertEqual(cell.runtimeInstallCount, 1, file: file, line: line)
        XCTAssertTrue(
            cell.resolverSeenAtRuntimeInstall === expected,
            "The resolver must be known before the runtime bindings install",
            file: file,
            line: line
        )
    }

    private func assertRefusal(
        _ expected: CellSigningOwnerError,
        _ message: String = "",
        file: StaticString = #filePath,
        line: UInt = #line,
        _ operation: () async throws -> Void
    ) async {
        do {
            try await operation()
            XCTFail("Expected \(expected) \(message)", file: file, line: line)
        } catch let error as CellSigningOwnerError {
            XCTAssertEqual(error, expected, message, file: file, line: line)
        } catch {
            XCTFail("Unexpected error \(error) \(message)", file: file, line: line)
        }
    }
}

/// Records which resolver the Cell could see in its initialiser and when its
/// runtime bindings were installed.
private final class OwningResolverProbeCell: GeneralCell {
    weak var resolverSeenInInitializer: CellResolver?
    weak var resolverSeenAtRuntimeInstall: CellResolver?
    var runtimeInstallCount = 0

    required init(owner: Identity) async {
        await super.init(owner: owner)
        resolverSeenInInitializer = owningResolver
    }

    required init(from decoder: Decoder) throws {
        try super.init(from: decoder)
        resolverSeenInInitializer = owningResolver
    }

    override func installCellRuntimeBindingsForAccess() async throws {
        runtimeInstallCount += 1
        resolverSeenAtRuntimeInstall = owningResolver
    }
}

private final class OwningResolverTestStorage: CellStorage, @unchecked Sendable {
    private let lock = NSLock()
    private var cells = [String: Data]()

    func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
        lock.lock()
        let data = cells[uuid]
        lock.unlock()
        guard let data, let cell = try decoder.decodeEmitCell(from: data) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return cell
    }

    func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
        try loadEmitCell(with: path, decoder: decoder)
    }

    func storeCell(cellName: String, cell: Codable, uuid: String) throws {
        let data = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
        lock.lock()
        cells[uuid] = data
        lock.unlock()
    }
}

/// A vault that lists an identity under a chosen UUID and public key while
/// holding a private key of its own.
private actor OwningResolverTestVault: IdentityVaultProtocol {
    enum Mode {
        /// Signs with the key it holds, which is the key it publishes.
        case signsWithHeldKey
        /// Publishes a key it has no private half of and refuses to sign.
        case refusesToSign
        /// Publishes a key it has no private half of and signs with its own.
        case signsWithAnotherKey
    }

    enum VaultError: Error {
        case noPrivateKey
    }

    private let mode: Mode
    private let reference = "owning-resolver-test:\(UUID().uuidString)"
    private let heldKey = Curve25519.Signing.PrivateKey()
    private var held: Identity?
    private(set) var signAttempts = 0

    init(mode: Mode) {
        self.mode = mode
    }

    /// Lists `uuid` with `publicKey`, or with the held key's public half.
    func hold(uuid: String, publicKey: Data?) {
        let identity = Identity(uuid, displayName: "held", identityVault: self)
        identity.homeVaultReference = reference
        identity.publicSecureKey = SecureKey(
            date: Date(),
            privateKey: false,
            use: .signature,
            algorithm: .EdDSA,
            size: 32,
            curveType: .Curve25519,
            x: nil,
            y: nil,
            compressedKey: publicKey ?? heldKey.publicKey.rawRepresentation
        )
        held = identity
    }

    func identityVaultReference() async -> String? { reference }
    func initialize() async -> IdentityVaultProtocol { self }
    func addIdentity(identity: inout Identity, for identityContext: String) async {}
    func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? { nil }
    func identity(forUUID uuid: String) async -> Identity? { held?.uuid == uuid ? held : nil }

    func identityExistInVault(_ identity: Identity) async -> Bool {
        guard let held, held.uuid == identity.uuid,
              let fingerprint = held.signingPublicKeyFingerprint else { return false }
        return fingerprint == identity.signingPublicKeyFingerprint
    }

    func saveIdentity(_ identity: Identity) async {}

    func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
        signAttempts += 1
        switch mode {
        case .refusesToSign:
            throw VaultError.noPrivateKey
        case .signsWithHeldKey, .signsWithAnotherKey:
            return try heldKey.signature(for: messageData)
        }
    }

    func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
        guard let compressedKey = identity.publicSecureKey?.compressedKey else { return false }
        return try Curve25519.Signing.PublicKey(rawRepresentation: compressedKey)
            .isValidSignature(signature, for: messageData)
    }

    func randomBytes64() async -> Data? {
        Data((0..<64).map { _ in UInt8.random(in: .min ... .max) })
    }

    func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) {
        ("test-key-\(tag)", "test-iv-\(tag)")
    }
}

/// A vault with its own reference that returns an identity another vault owns.
private actor OwningResolverRelayVault: IdentityVaultProtocol {
    enum VaultError: Error {
        case notSupported
    }

    private let identity: Identity
    private let reference = "owning-resolver-relay:\(UUID().uuidString)"

    init(identity: Identity) {
        self.identity = identity
    }

    func identityVaultReference() async -> String? { reference }
    func initialize() async -> IdentityVaultProtocol { self }
    func addIdentity(identity: inout Identity, for identityContext: String) async {}
    func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? { nil }
    func identity(forUUID uuid: String) async -> Identity? { identity.uuid == uuid ? identity : nil }
    func identityExistInVault(_ identity: Identity) async -> Bool { identity.uuid == self.identity.uuid }
    func saveIdentity(_ identity: Identity) async {}
    func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
        throw VaultError.notSupported
    }
    func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool { false }
    func randomBytes64() async -> Data? { nil }
    func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) {
        throw VaultError.notSupported
    }
}
