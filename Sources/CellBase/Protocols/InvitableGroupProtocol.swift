// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// A cell-local admission decision. Possession of this value grants no access.
public struct GroupInvitation: Codable, Equatable, Sendable {
    public let id: String
    public let cellUUID: String
    public let subjectUUID: String
    public let signingKeyFingerprint: String
    public let expiresAt: Date?

    private enum CodingKeys: String, CodingKey, CaseIterable {
        case id, cellUUID, subjectUUID, signingKeyFingerprint, expiresAt
    }
}

extension GroupInvitation {
    // Keep the synthesized memberwise initializer and Encodable representation.
    // Do not silently accept a constraint the receiving implementation ignores.
    public init(from decoder: Decoder) throws {
        let raw = try decoder.container(keyedBy: DynamicCodingKey.self)
        let allowed = Set(CodingKeys.allCases.map(\.rawValue))
        guard raw.allKeys.allSatisfy({ allowed.contains($0.stringValue) }) else {
            throw Swift.DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Unknown group invitation field"))
        }
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        id = try fields.decode(String.self, forKey: .id)
        cellUUID = try fields.decode(String.self, forKey: .cellUUID)
        subjectUUID = try fields.decode(String.self, forKey: .subjectUUID)
        signingKeyFingerprint = try fields.decode(String.self, forKey: .signingKeyFingerprint)
        expiresAt = try fields.decodeIfPresent(Date.self, forKey: .expiresAt)
        guard !id.isEmpty, !cellUUID.isEmpty, !subjectUUID.isEmpty, !signingKeyFingerprint.isEmpty else {
            throw Swift.DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath,
                                                     debugDescription: "Empty group invitation field"))
        }
    }

    func matches(cell: String, uuid: String, fingerprint: String) -> Bool {
        cellUUID == cell && subjectUUID == uuid && signingKeyFingerprint == fingerprint
    }

    func permitsAdmission(at instant: Date) -> Bool {
        expiresAt.map { $0 > instant } ?? true
    }
}

public protocol InvitableGroupProtocol: GroupProtocol {
    func invite(_ subject: Identity, expiresAt: Date?, requester: Identity) async throws -> GroupInvitation
    func revokeInvitation(id: String, requester: Identity) async throws
    /// A nil fingerprint removes every signing key under the UUID.
    func removeMember(uuid: String, signingKeyFingerprint: String?, requester: Identity) async throws
}
