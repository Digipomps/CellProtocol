// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// A status list carries no signed time of its own that moves: its
// `issuedAt` is signed when the list changes, and a list that does not
// change is the same bytes for as long as it holds. A node that mirrors a
// group elsewhere therefore cannot tell from the list alone that it is
// still the group's current one: whoever answers its fetch could keep
// answering with the last list it saw.
//
// The group's vault signs, with the same custodian key, a short statement
// beside the list: "the list at this sequence, with this hash, is my
// current list at this instant". It signs a new one at most once a minute,
// when the list is read, and at once for a new list. A mirror elsewhere
// installs a list only beside a statement for exactly that list, signed by
// the trusted issuer, and counts the mirror's age from the statement's
// instant, not from when the bytes reached it. A source that replays old
// bytes then keeps the mirror fresh for at most the window past the last
// statement the group signed, and checks read `unknown` after that.
//
// The statement binds nothing else: it is not a list, a credential or a
// journal entry, and its signed form has a `type` of its own, so it cannot
// be taken for any of them.

/// The group's signed word that a status list is still its current one.
public struct GroupStatusFreshness: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    /// The `type` of every statement, so its signed bytes are never those
    /// of a list or a credential.
    public static let statementType = "GroupStatusFreshness"
    /// How old a statement the vault holds may be before it signs a new one
    /// when the list is read.
    public static let reissueInterval: TimeInterval = 60

    public var type: String
    public var version: Int
    public var organizationAnchorID: String
    /// did:key of the custodian key that signs the list and this statement.
    public var issuerDID: String
    /// The sequence of the list the statement is about.
    public var sequence: Int
    /// Base64 of the list's `payloadHash()`.
    public var statusListHash: String
    /// ISO 8601: the instant, on the group's clock, at which the list was
    /// the group's current one.
    public var attestedAt: String
    public var signature: Data?

    /// An unsigned statement that `list` is current at `instant`.
    public init(current list: OrganizationRoleStatusList, at instant: Date) throws {
        self.type = Self.statementType
        self.version = 1
        self.organizationAnchorID = list.organizationAnchorID
        self.issuerDID = list.issuerDID
        self.sequence = list.sequence
        self.statusListHash = try list.payloadHash().base64EncodedString()
        self.attestedAt = Self.instantText(instant)
        self.signature = nil
    }

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self, excludingTopLevelKeys: ["signature"])
    }

    /// The instant the statement names, or nil when it names none.
    public var attestedInstant: Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: attestedAt) ?? ISO8601DateFormatter().date(from: attestedAt)
    }

    /// True when the statement is about exactly `list`: its issuer, anchor,
    /// sequence and payload hash. The signatures are not checked here.
    public func isAbout(_ list: OrganizationRoleStatusList) -> Bool {
        guard type == Self.statementType,
              issuerDID == list.issuerDID,
              organizationAnchorID == list.organizationAnchorID,
              sequence == list.sequence,
              let hash = try? list.payloadHash() else {
            return false
        }
        return statusListHash == hash.base64EncodedString()
    }

    /// True when the statement is signed by the key of its `issuerDID`.
    public func signatureIsValid() -> Bool {
        guard let signature,
              let payload = try? canonicalPayloadData(),
              let material = try? DIDKeyParser.extractPublicKeyAndDID(from: issuerDID) else {
            return false
        }
        let algorithm: CurveAlgorithm
        switch material.curveType {
        case .Curve25519: algorithm = .EdDSA
        case .P256: algorithm = .ECDSA
        case .secp256k1: return false
        }
        return IdentityPublicKeySignatureVerifier.verify(
            signature: signature,
            messageData: payload,
            descriptor: IdentityPublicKeyDescriptor(uuid: issuerDID, publicKey: material.publicKey,
                                                    algorithm: algorithm, curveType: material.curveType)
        )
    }

    static func instantText(_ instant: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: instant)
    }
}

/// The parts of a group cell's `status.list` answer a mirror relies on, and
/// the names of every field of that answer, for a consumer that fetches it
/// over its own transport.
public struct GroupStatusListAnswer: Equatable, Sendable {
    /// The field names of `status.list`.
    public enum Field {
        /// The signed list, as JSON bytes.
        public static let statusListJSON = "statusListJSON"
        /// The group's signed statement that the list is current, as JSON
        /// bytes (`GroupStatusFreshness`).
        public static let freshnessJSON = "freshnessJSON"
        /// The list's issuer DID, anchor and sequence, repeated for a reader
        /// that only looks. A mirror relies on the signed bytes alone.
        public static let issuerDID = "issuerDID"
        public static let organizationAnchorID = "organizationAnchorID"
        public static let sequence = "sequence"
        /// How often the group's node offers the list to its own mirror
        /// again, in whole seconds.
        public static let heartbeatSeconds = "heartbeatSeconds"
    }

    /// The signed list's JSON bytes. Untrusted until a mirror checks them.
    public let statusListJSON: Data
    /// The signed statement's JSON bytes, when the answer carries one.
    /// Untrusted until a mirror checks them.
    public let freshnessJSON: Data?

    public init(statusListJSON: Data, freshnessJSON: Data?) {
        self.statusListJSON = statusListJSON
        self.freshnessJSON = freshnessJSON
    }

    /// Reads a `status.list` answer. Nil when it carries no list bytes.
    public init?(_ answer: ValueType) {
        guard case .object(let object) = answer,
              case .data(let list)? = object[Field.statusListJSON] else {
            return nil
        }
        let freshness: Data?
        if case .data(let bytes)? = object[Field.freshnessJSON] {
            freshness = bytes
        } else {
            freshness = nil
        }
        self.init(statusListJSON: list, freshnessJSON: freshness)
    }
}
