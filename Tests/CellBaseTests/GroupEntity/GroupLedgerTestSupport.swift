// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import CellBase

/// A key that signs ledger heads in tests: the node owner's, or an
/// attacker's. Derived from a label, so the same on every run.
struct GroupLedgerTestNode: @unchecked Sendable {
    let key: Curve25519.Signing.PrivateKey
    let descriptor: IdentityPublicKeyDescriptor

    init(_ label: String, uuid: String) {
        let seed = Data(SHA256.hash(data: Data("haven-group-ledger-test/\(label)".utf8)))
        self.init(key: try! Curve25519.Signing.PrivateKey(rawRepresentation: seed), name: label, uuid: uuid)
    }

    init(key: Curve25519.Signing.PrivateKey, name: String, uuid: String) {
        self.key = key
        self.descriptor = IdentityPublicKeyDescriptor(
            uuid: uuid, displayName: name, publicKey: key.publicKey.rawRepresentation,
            algorithm: .EdDSA, curveType: .Curve25519)
    }

    func sign(_ data: Data) -> Data {
        try! key.signature(for: data)
    }
}

/// Builds ledgers the way a node does, and the way someone who holds the
/// storage (or a key that is not the node's) would.
enum GroupLedgerForge {
    static func empty(_ node: GroupLedgerTestNode) throws -> GroupLedger {
        try GroupLedger.empty(
            nodeKey: node.descriptor,
            signature: node.sign(try GroupLedger.emptySigningData(nodeKey: node.descriptor)))
    }

    /// One honest append.
    static func appending(
        _ ledger: GroupLedger,
        _ entry: GroupLedgerEntry,
        node: GroupLedgerTestNode,
        actor: IdentityPublicKeyDescriptor? = nil,
        now: Date
    ) throws -> GroupLedger {
        let prepared = try ledger.prepare(
            entry, actor: actor ?? node.descriptor, nodeKey: node.descriptor, now: now)
        return try ledger.committing(prepared, signature: node.sign(prepared.signingData))
    }

    /// A record with some of its JSON fields changed. Data fields are base64
    /// strings; a key set to nil is left out.
    static func altered(
        _ record: GroupLedgerRecord, _ change: (inout [String: Any]) -> Void
    ) throws -> GroupLedgerRecord {
        var object = try JSONSerialization.jsonObject(with: try JSONEncoder().encode(record)) as! [String: Any]
        change(&object)
        return try JSONDecoder().decode(
            GroupLedgerRecord.self, from: try JSONSerialization.data(withJSONObject: object))
    }

    static func head(
        sequence: UInt64, headHash: Data, signer: GroupLedgerTestNode,
        claiming nodeKey: IdentityPublicKeyDescriptor? = nil
    ) throws -> GroupLedgerHead {
        let key = nodeKey ?? signer.descriptor
        return GroupLedgerHead(
            sequence: sequence, headHash: headHash, nodeKey: key,
            signature: signer.sign(try GroupLedgerHead.signingData(sequence: sequence, headHash: headHash, nodeKey: key)))
    }

    /// The records in the order given, renumbered and re-chained, under a
    /// head `signer` signs while naming `nodeKey` as the node. With the node
    /// itself as signer this is a ledger whose chain and signature hold
    /// whatever the records say.
    static func chained(
        _ records: [GroupLedgerRecord], signer: GroupLedgerTestNode,
        claiming nodeKey: IdentityPublicKeyDescriptor? = nil
    ) throws -> GroupLedger {
        var previous = GroupLedger.originHash
        var out: [GroupLedgerRecord] = []
        for (index, record) in records.enumerated() {
            let next = try altered(record) {
                $0["sequence"] = index + 1
                $0["previousRecordHash"] = previous.base64EncodedString()
            }
            previous = try next.recordHash()
            out.append(next)
        }
        return GroupLedger(
            records: out,
            head: try head(sequence: UInt64(out.count), headHash: previous, signer: signer, claiming: nodeKey))
    }
}
