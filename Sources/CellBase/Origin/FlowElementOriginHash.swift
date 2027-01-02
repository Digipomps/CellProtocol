// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public enum CellOriginError: Error, Equatable {
    /// The element does not survive its own wire encoding, so a receiver could
    /// never recompute the hash. Such elements are sent unsigned.
    case contentDoesNotSurviveWire
    case invalidCellUUID
    case invalidStoredKey
    case ownerHasNoSigningKey
    case signingFailed
    case ownerMismatch
    case statementNotForThisCell
    case invalidStatement
    case notOwner
    case revoked
}

/// The one hash a cell signs and a receiver recomputes.
///
/// It is taken over the JSON the element has on the wire, in RFC 8785 form, so
/// it does not depend on Swift types the wire cannot carry: an `.integer` that
/// arrives as a `.number` and data that arrives as base64 text hash the same.
/// `hops` is transport state and the proof itself is excluded.
///
/// `FlowHasher.payloadHash` tags values with their Swift type and is not stable
/// across the bridge. It is left as it is for `FlowEnvelope`.
public enum FlowElementOriginHash {
    public static let format = "haven.flow-element.v1"

    public static func canonicalData(for element: FlowElement) throws -> Data {
        var bare = element
        bare.hops = 0
        bare.originProof = nil
        let wire = try JCSCanonicalizer.parse(try JSONEncoder().encode(bare))
        return try JCSCanonicalizer.canonicalize(.object([
            "format": .string(format),
            "element": wire
        ]))
    }

    /// Lowercase hex SHA-256. Makes no promise that a receiver gets the same value.
    public static func hash(of element: FlowElement) throws -> String {
        FlowHasher.sha256Hex(try canonicalData(for: element))
    }

    /// The hash, if the element comes out of an encode and decode unchanged.
    public static func hashSurvivingWire(of element: FlowElement) throws -> String {
        let before = try canonicalData(for: element)
        let received = try JSONDecoder().decode(FlowElement.self, from: try JSONEncoder().encode(element))
        guard try canonicalData(for: received) == before else {
            throw CellOriginError.contentDoesNotSurviveWire
        }
        return FlowHasher.sha256Hex(before)
    }
}
