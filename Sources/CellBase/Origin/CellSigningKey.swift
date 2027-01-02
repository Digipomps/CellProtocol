// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Crypto
import Foundation

/// A cell's own signing key. It belongs to the cell, not to the cell's owner or
/// to any other Identity, and it signs only flow the cell itself emits.
public struct CellSigningKey: Sendable {
    public let cellUUID: String
    private let privateKey: Curve25519.Signing.PrivateKey

    public init(cellUUID: String) {
        self.cellUUID = cellUUID
        privateKey = Curve25519.Signing.PrivateKey()
    }

    init(cellUUID: String, rawRepresentation: Data) throws {
        guard let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: rawRepresentation) else {
            throw CellOriginError.invalidStoredKey
        }
        self.cellUUID = cellUUID
        privateKey = key
    }

    public var publicKey: Data { privateKey.publicKey.rawRepresentation }
    public var fingerprint: String { Self.fingerprint(ofPublicKey: publicKey) }
    var rawRepresentation: Data { privateKey.rawRepresentation }

    func signature(for data: Data) throws -> Data { try privateKey.signature(for: data) }

    /// Lowercase hex SHA-256 of the 32 raw Ed25519 public key bytes.
    public static func fingerprint(ofPublicKey publicKey: Data) -> String {
        FlowHasher.sha256Hex(publicKey)
    }

    static func verify(_ signature: Data, for data: Data, publicKey: Data) -> Bool {
        guard publicKey.count == 32, signature.count == 64,
              let key = try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey) else { return false }
        return key.isValidSignature(signature, for: data)
    }
}

/// The scaffold's store for cell keys, separate from every identity vault.
public protocol CellKeyStoreProtocol: Sendable {
    /// Returns the cell's key, making one the first time. A cell restored without
    /// its key gets a new one, and its owner must vouch again.
    func signingKey(forCell cellUUID: String) async throws -> CellSigningKey
    func ownershipStatement(forCell cellUUID: String) async throws -> CellOwnershipStatement?
    func setOwnershipStatement(_ statement: CellOwnershipStatement?, forCell cellUUID: String) async throws
    /// Revoked statements stay revoked, also after a restart.
    func recordRevoked(_ ownershipRef: String, forCell cellUUID: String) async throws
    func isRevoked(_ ownershipRef: String, forCell cellUUID: String) async throws -> Bool
}

/// Keys live only as long as the process. For tests and development.
public actor EphemeralCellKeyStore: CellKeyStoreProtocol {
    private var keys: [String: CellSigningKey] = [:]
    private var statements: [String: CellOwnershipStatement] = [:]
    private var revoked: [String: Set<String>] = [:]

    public init() {}

    public func signingKey(forCell cellUUID: String) async throws -> CellSigningKey {
        if let key = keys[cellUUID] { return key }
        let key = CellSigningKey(cellUUID: cellUUID)
        keys[cellUUID] = key
        return key
    }

    public func ownershipStatement(forCell cellUUID: String) async throws -> CellOwnershipStatement? {
        statements[cellUUID]
    }

    public func setOwnershipStatement(_ statement: CellOwnershipStatement?, forCell cellUUID: String) async throws {
        statements[cellUUID] = statement
    }

    public func recordRevoked(_ ownershipRef: String, forCell cellUUID: String) async throws {
        revoked[cellUUID, default: []].insert(ownershipRef)
    }

    public func isRevoked(_ ownershipRef: String, forCell cellUUID: String) async throws -> Bool {
        revoked[cellUUID]?.contains(ownershipRef) ?? false
    }
}

/// One encrypted file per cell key, sealed with the scaffold's persistence master
/// key. Without a master key nothing is written and the cell stays unsigned.
public actor FileCellKeyStore: CellKeyStoreProtocol {
    private let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func signingKey(forCell cellUUID: String) async throws -> CellSigningKey {
        let url = try file(cellUUID, "cellkey")
        if FileManager.default.fileExists(atPath: url.path) { return try readKey(cellUUID, at: url) }
        let key = CellSigningKey(cellUUID: cellUUID)
        let sealed = try CellPersistenceCrypto.encodeForStorage(
            plaintext: key.rawRepresentation,
            uuid: Self.storageName(cellUUID),
            options: CellStorageWriteOptions(encryptedAtRestRequired: true)
        )
        try prepareDirectory()
        let temporary = directory.appendingPathComponent(".\(UUID().uuidString).tmp")
        defer { try? FileManager.default.removeItem(at: temporary) }
        try sealed.write(to: temporary)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temporary.path)
        do {
            // A hard link fails if the name exists, so an existing key is never replaced.
            try FileManager.default.linkItem(at: temporary, to: url)
        } catch {
            guard FileManager.default.fileExists(atPath: url.path) else { throw error }
        }
        return try readKey(cellUUID, at: url)
    }

    public func ownershipStatement(forCell cellUUID: String) async throws -> CellOwnershipStatement? {
        let url = try file(cellUUID, "ownership.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try JSONDecoder().decode(CellOwnershipStatement.self, from: Data(contentsOf: url))
    }

    public func setOwnershipStatement(_ statement: CellOwnershipStatement?, forCell cellUUID: String) async throws {
        let url = try file(cellUUID, "ownership.json")
        guard let statement else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try prepareDirectory()
        try JSONEncoder().encode(statement).write(to: url, options: .atomic)
    }

    public func recordRevoked(_ ownershipRef: String, forCell cellUUID: String) async throws {
        let all = try revokedReferences(cellUUID).union([ownershipRef]).sorted()
        try prepareDirectory()
        try JSONEncoder().encode(all).write(to: try file(cellUUID, "revoked.json"), options: .atomic)
    }

    public func isRevoked(_ ownershipRef: String, forCell cellUUID: String) async throws -> Bool {
        try revokedReferences(cellUUID).contains(ownershipRef)
    }

    private func revokedReferences(_ cellUUID: String) throws -> Set<String> {
        let url = try file(cellUUID, "revoked.json")
        guard FileManager.default.fileExists(atPath: url.path) else { return [] }
        return try JSONDecoder().decode(Set<String>.self, from: Data(contentsOf: url))
    }

    private func readKey(_ cellUUID: String, at url: URL) throws -> CellSigningKey {
        let stored = try Data(contentsOf: url)
        // Bound to this cell: a file copied from another cell does not open.
        guard CellPersistenceCrypto.isEncryptedEnvelope(stored) else { throw CellOriginError.invalidStoredKey }
        let raw = try CellPersistenceCrypto.decodeFromStorage(stored: stored, uuid: Self.storageName(cellUUID))
        return try CellSigningKey(cellUUID: cellUUID, rawRepresentation: raw)
    }

    private func prepareDirectory() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    private func file(_ cellUUID: String, _ kind: String) throws -> URL {
        guard UUID(uuidString: cellUUID) != nil else { throw CellOriginError.invalidCellUUID }
        return directory.appendingPathComponent("\(cellUUID.uppercased()).\(kind)")
    }

    private static func storageName(_ cellUUID: String) -> String { "cell-origin-key:\(cellUUID.uppercased())" }
}
