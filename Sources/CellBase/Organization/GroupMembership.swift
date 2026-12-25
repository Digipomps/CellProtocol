// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// purpose://candidate.medlemsbevis-gruppe.national-id-admits.one-per-number
// purpose://candidate.medlemsbevis-gruppe.revoke-and-leave
//
// A group that admits members by eID must know whether a national identity
// number already has a membership, without keeping the number. It keeps a
// pseudonym instead: an HMAC of the number under a key only the group holds.
//
// What this gives, and what it does not:
// - The same number gives the same pseudonym in the same group, so the group
//   can refuse a second membership for one number.
// - Two groups with different keys get unrelated pseudonyms for one number.
// - Whoever holds the group's key (in practice whoever runs the node) can
//   compute the pseudonym of any number. Numbers are few enough to try them
//   all, so without the key secret this is no protection; a plain hash would
//   be none at all.
// - It knows nothing about a second nationality, a D-nummer that later became
//   a fødselsnummer, or a new number after a change of legal gender. Those are
//   different numbers and so different pseudonyms.
//
// The pseudonym is never put in the membership credential.

public enum GroupNationalIDError: Error, Equatable, Sendable {
    /// The number is not eleven digits.
    case malformedNumber
    /// The group's pseudonym key is shorter than 32 bytes.
    case keyTooShort
}

/// The group's stable pseudonym for one national identity number.
public enum GroupNationalIDPseudonym {
    public static let domain = "haven.group-national-id-pseudonym.v1"

    /// Countries the group can take numbers from. Norway only for now.
    public enum Country: String, Codable, Sendable {
        case norway = "NO"
    }

    /// Hex-encoded HMAC-SHA256 under `key` of, in order, the domain, the
    /// group's anchor id, the country code and the number (spaces removed),
    /// each as a 4-byte big-endian length followed by its UTF-8 bytes. The
    /// encoding is spelled out so Python and Go compute the same value.
    public static func derive(
        key: Data,
        groupAnchorID: String,
        country: Country = .norway,
        number: String
    ) throws -> String {
        guard key.count >= 32 else { throw GroupNationalIDError.keyTooShort }
        let digits = number.filter { $0 != " " }
        guard digits.count == 11, digits.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            throw GroupNationalIDError.malformedNumber
        }
        var message = Data()
        for field in [domain, groupAnchorID, country.rawValue, digits] {
            let bytes = Data(field.utf8)
            var length = UInt32(bytes.count).bigEndian
            message.append(Data(bytes: &length, count: 4))
            message.append(bytes)
        }
        let code = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key))
        return Data(code).map { String(format: "%02x", $0) }.joined()
    }
}

public enum GroupMembershipRegisterError: Error, Equatable, Sendable {
    /// The pseudonym already has a membership held by another identity. The
    /// caller may offer to move it (`move`).
    case numberAlreadyMember(membershipID: String)
    /// This identity already holds a membership.
    case identityAlreadyMember(membershipID: String)
    case unknownMembership(String)
    /// There is no eID membership for this pseudonym to move.
    case nothingToMove
}

/// Who is a member of one group, and for eID members, under which pseudonym.
/// No number is ever stored here.
public struct GroupMembershipRegister: Codable, Equatable, Sendable {
    public struct Entry: Codable, Equatable, Sendable {
        /// Stays the same when the membership moves to a new identity, so a
        /// vote counted per membership is not counted twice.
        public var membershipID: String
        public var subjectUUID: String
        public var credentialID: String
        public var admittedVia: OrganizationRoleCredential.AdmissionRoute
        /// Only for eID members. Deleted with the entry when the member leaves.
        public var pseudonym: String?
        /// When the member agreed to what is stored. Only for eID members.
        public var consentedAt: String?
        public var admittedAt: String
    }

    /// The result of a move: the credential to revoke and the entry now held.
    public struct Move: Equatable, Sendable {
        public var revokedCredentialID: String
        public var previousSubjectUUID: String
        public var entry: Entry
    }

    public private(set) var entries: [Entry]

    public init(entries: [Entry] = []) {
        self.entries = entries
    }

    /// The membership a pseudonym holds, if any.
    public func entry(forPseudonym pseudonym: String) -> Entry? {
        entries.first { $0.pseudonym == pseudonym }
    }

    public func entry(forSubject subjectUUID: String) -> Entry? {
        entries.first { $0.subjectUUID == subjectUUID }
    }

    public func entry(forCredential credentialID: String) -> Entry? {
        entries.first { $0.credentialID == credentialID }
    }

    /// Records an eID admission. Refuses a number that already has a
    /// membership, and an identity that already has one.
    public mutating func admitByNationalID(
        pseudonym: String,
        subjectUUID: String,
        credentialID: String,
        consentedAt: String,
        admittedAt: String
    ) throws -> Entry {
        if let held = entry(forPseudonym: pseudonym) {
            throw GroupMembershipRegisterError.numberAlreadyMember(membershipID: held.membershipID)
        }
        if let held = entry(forSubject: subjectUUID) {
            throw GroupMembershipRegisterError.identityAlreadyMember(membershipID: held.membershipID)
        }
        let entry = Entry(membershipID: UUID().uuidString, subjectUUID: subjectUUID, credentialID: credentialID,
                          admittedVia: .nationalIDNorway, pseudonym: pseudonym, consentedAt: consentedAt,
                          admittedAt: admittedAt)
        entries.append(entry)
        return entry
    }

    /// Records a moderator's admission. There is no number, so nothing stops
    /// one person from holding a second membership under another identity.
    public mutating func admitByModerator(subjectUUID: String, credentialID: String, admittedAt: String) throws -> Entry {
        if let held = entry(forSubject: subjectUUID) {
            throw GroupMembershipRegisterError.identityAlreadyMember(membershipID: held.membershipID)
        }
        let entry = Entry(membershipID: UUID().uuidString, subjectUUID: subjectUUID, credentialID: credentialID,
                          admittedVia: .moderator, pseudonym: nil, consentedAt: nil, admittedAt: admittedAt)
        entries.append(entry)
        return entry
    }

    /// Moves the eID membership for `pseudonym` to a new identity after a
    /// fresh eID proof. The membership id stays; the old credential must be
    /// revoked by the caller, and moderators told.
    public mutating func move(
        pseudonym: String,
        toSubject subjectUUID: String,
        newCredentialID: String,
        consentedAt: String,
        movedAt: String
    ) throws -> Move {
        guard let index = entries.firstIndex(where: { $0.pseudonym == pseudonym }) else {
            throw GroupMembershipRegisterError.nothingToMove
        }
        if let held = entry(forSubject: subjectUUID), held.pseudonym != pseudonym {
            throw GroupMembershipRegisterError.identityAlreadyMember(membershipID: held.membershipID)
        }
        let previous = entries[index]
        entries[index].subjectUUID = subjectUUID
        entries[index].credentialID = newCredentialID
        entries[index].consentedAt = consentedAt
        entries[index].admittedAt = movedAt
        return Move(revokedCredentialID: previous.credentialID, previousSubjectUUID: previous.subjectUUID, entry: entries[index])
    }

    /// Removes the membership, and with it the pseudonym. Returns the
    /// credential the caller must revoke.
    @discardableResult
    public mutating func leave(membershipID: String) throws -> Entry {
        guard let index = entries.firstIndex(where: { $0.membershipID == membershipID }) else {
            throw GroupMembershipRegisterError.unknownMembership(membershipID)
        }
        return entries.remove(at: index)
    }
}
