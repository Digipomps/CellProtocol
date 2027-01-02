// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The signer a running cell uses. Empty until the cell's owner, or the runtime
/// installing it, turns signing on.
final class CellOriginSigningState: @unchecked Sendable {
    private let lock = NSLock()
    private var signer: CellOriginSigner?
    private var store: CellKeyStoreProtocol?

    var current: (signer: CellOriginSigner?, store: CellKeyStoreProtocol?) {
        lock.withLock { (signer, store) }
    }

    func install(_ signer: CellOriginSigner, store: CellKeyStoreProtocol) {
        lock.withLock { self.signer = signer; self.store = store }
    }

    /// For flow the cell emits itself. A proof from elsewhere never survives.
    func signAsOwnFlow(_ element: inout FlowElement) {
        element.originProof = nil
        guard let signer = current.signer else { return }
        do {
            element = try signer.sign(element)
        } catch {
            CellBase.diagnosticLog("origin_unsigned cell=\(signer.cellUUID) topic=\(element.topic) reason=\(error)", domain: .flow)
        }
    }

    /// Compares with what this cell received, not with the proof: an element that
    /// was already tampered with must still reach the receiver as a mismatch.
    func takeOverIfChanged(_ element: inout FlowElement, from received: FlowElement, cellUUID: String) {
        guard element.originProof != nil else { return }
        let before = try? FlowElementOriginHash.hash(of: received)
        if element.originProof == received.originProof, before != nil,
           before == (try? FlowElementOriginHash.hash(of: element)) { return }
        element.origin = cellUUID
        signAsOwnFlow(&element)
    }
}

public extension GeneralCell {
    /// Makes this cell sign the flow it emits through its own emitter. Off by
    /// default. `pushFlowElement` is never signed: others with feed access use it.
    ///
    /// Returns false when no owner has vouched for the key yet. The flow is then
    /// signed, but receivers show it as unconfirmed.
    @_spi(HAVENRuntime)
    @discardableResult
    func enableOriginSigning(keyStore: CellKeyStoreProtocol, requester: Identity) async throws -> Bool {
        guard await isAllowedToManageOriginSigning(requester: requester) else { throw CellOriginError.notOwner }
        let key = try await keyStore.signingKey(forCell: uuid)
        guard key.cellUUID == uuid else { throw CellOriginError.statementNotForThisCell }
        var statement = try await keyStore.ownershipStatement(forCell: uuid)
        if let stored = statement {
            let revoked = try await keyStore.isRevoked(try stored.reference(), forCell: uuid)
            if revoked || !vouches(stored, for: key) { statement = nil }
        }
        originSigning.install(try CellOriginSigner(key: key, ownership: statement), store: keyStore)
        return statement != nil
    }

    /// What the owner must sign, once. An owner whose key is on their own device
    /// signs it there and hands it back through `acceptOwnershipStatement`.
    func ownershipStatementDraft(validity: TimeInterval = CellOwnershipStatement.defaultValidity) async throws -> CellOwnershipStatement {
        guard let store = originSigning.current.store else { throw CellOriginError.invalidStoredKey }
        let key = try await store.signingKey(forCell: uuid)
        return try CellOwnershipStatement(cellUUID: uuid, cellPublicKey: key.publicKey, owner: owner, validity: validity)
    }

    /// The signature is the authority here, so the caller need not be the owner.
    /// Only the cell's stored owner, with the stored key, is accepted.
    func acceptOwnershipStatement(_ statement: CellOwnershipStatement) async throws {
        guard let store = originSigning.current.store else { throw CellOriginError.invalidStoredKey }
        let key = try await store.signingKey(forCell: uuid)
        guard statement.cellUUID == uuid, statement.cellPublicKey == key.publicKey else {
            throw CellOriginError.statementNotForThisCell
        }
        guard statement.hasValidSignature else { throw CellOriginError.invalidStatement }
        guard vouches(statement, for: key) else { throw CellOriginError.ownerMismatch }
        guard try await !store.isRevoked(try statement.reference(), forCell: uuid) else {
            throw CellOriginError.revoked
        }
        let signer = try CellOriginSigner(key: key, ownership: statement)
        try await store.setOwnershipStatement(statement, forCell: uuid)
        originSigning.install(signer, store: store)
    }

    /// Stops this cell from using a statement its owner has revoked.
    func acceptOwnershipRevocation(_ revocation: CellOwnershipRevocation) async throws {
        guard let store = originSigning.current.store,
              let statement = try await store.ownershipStatement(forCell: uuid),
              revocation.revokes(statement) else { throw CellOriginError.invalidStatement }
        // Recorded first, so the old statement cannot be handed in again.
        try await store.recordRevoked(revocation.ownershipRef, forCell: uuid)
        try await store.setOwnershipStatement(nil, forCell: uuid)
        originSigning.install(try CellOriginSigner(key: try await store.signingKey(forCell: uuid), ownership: nil), store: store)
    }

    private func vouches(_ statement: CellOwnershipStatement, for key: CellSigningKey) -> Bool {
        statement.cellUUID == uuid && statement.cellPublicKey == key.publicKey
            && statement.ownerIdentityUUID == owner.uuid
            && statement.ownerKeyFingerprint == owner.signingPublicKeyFingerprint
            && statement.hasValidSignature
    }
}
