// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.gruppeeid-celle.members-have-access
//
// A cell owned by an organization has the organization key as its owner, and
// no host holds that key. Nobody can be let in by the host. Access is a
// Contract the vault signs with the organization key under an approved
// proposal, which the subject then presents to the cell
// (GeneralCell.acceptExternallySignedAgreement). Taking access away is a
// ContractRevocation signed the same way.
//
// What the approvers approve is the description below: which cell, which
// subject, which grants, for how long. The vault adds two things the approvers
// do not see: the contract's id and the moment it signs. A proposal may wait
// days for its approvals, and an agreement that started counting when it was
// proposed could be spent before it was signed.

public enum OrganizationCellAccessError: Error, Equatable, Sendable {
    case unreadable
    /// The agreement's owner is not the organization key.
    case agreementNotOwnedByOrganization
    case agreementNotSigned
    /// The agreement does not name both the organization and the subject as signatories.
    case signatoriesIncomplete
    case contractNotBoundToACell
    /// The contract was not signed by this organization's key.
    case contractNotSignedByOrganization
    /// The duration is not above zero and within what a Contract may last.
    case agreementDurationInvalid
    /// The policy lets only members with a named role into its cells, and the
    /// subject is not one of them.
    case subjectNotEligible
    /// The subject was taken out of the cell after this admission was proposed.
    case admissionOlderThanRemoval
    /// What was signed does not read back as what was approved. Nothing is
    /// stored or handed out.
    case signedDocumentNotAccountable
}

/// What the approvers of a `cell.admit` proposal approve.
public struct OrganizationCellAdmission: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    public var version: Int
    public var organizationAnchorID: String
    public var cellUUID: String
    public var domain: String
    public var subject: IdentityPublicKeyDescriptor
    /// Hash of the agreement the contract will carry, with sorted keys.
    public var agreementHash: Data
    /// "keypath:permission", sorted. Shown to the approvers.
    public var grants: [String]
    public var durationSeconds: Int

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self)
    }

    public func payloadHash() throws -> Data {
        OrganizationHashing.sha256(try canonicalPayloadData())
    }

    /// What the approver is shown, derived only from this description.
    public func summary(displayName: String) -> String {
        "\(displayName) slipper \(OwnerChange.label(subject)) inn i cellen \(cellUUID) (\(domain)) med "
            + "\(grants.joined(separator: ", ")) i \(durationSeconds) sekunder."
    }

    /// Reads the agreement and describes the admission. Fails closed when the
    /// agreement could not become a contract the cell accepts from this
    /// organization: it must be signed, owned by the organization key and name
    /// both parties.
    static func describing(
        agreementData: Data,
        subject: IdentityPublicKeyDescriptor,
        cellUUID: String,
        domain: String,
        organizationAnchorID: String,
        custodianKey: IdentityPublicKeyDescriptor
    ) throws -> (admission: OrganizationCellAdmission, agreement: Agreement) {
        guard let agreement = try? JSONDecoder().decode(Agreement.self, from: agreementData),
              let canonical = try? OrganizationCellAccess.sortedEncoder().encode(agreement) else {
            throw OrganizationCellAccessError.unreadable
        }
        guard OrganizationCellAccess.identity(agreement.owner, holds: custodianKey) else {
            throw OrganizationCellAccessError.agreementNotOwnedByOrganization
        }
        guard agreement.state == .signed else { throw OrganizationCellAccessError.agreementNotSigned }
        guard agreement.duration > 0, TimeInterval(agreement.duration) <= Contract.maximumDuration else {
            throw OrganizationCellAccessError.agreementDurationInvalid
        }
        guard agreement.signatories.contains(where: { OrganizationCellAccess.identity($0, holds: custodianKey) }),
              agreement.signatories.contains(where: { OrganizationCellAccess.identity($0, holds: subject) }) else {
            throw OrganizationCellAccessError.signatoriesIncomplete
        }
        let admission = OrganizationCellAdmission(
            version: 1,
            organizationAnchorID: organizationAnchorID,
            cellUUID: cellUUID,
            domain: domain,
            subject: subject,
            agreementHash: OrganizationHashing.sha256(canonical),
            grants: OrganizationCellAccess.grants(of: agreement),
            durationSeconds: agreement.duration
        )
        return (admission, agreement)
    }
}

/// What the approvers of a `cell.remove` proposal approve.
public struct OrganizationCellRemoval: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    public var version: Int
    public var organizationAnchorID: String
    public var cellUUID: String
    public var domain: String
    public var subjectUUID: String
    public var contractUUID: String
    public var agreementUUID: String

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self)
    }

    public func payloadHash() throws -> Data {
        OrganizationHashing.sha256(try canonicalPayloadData())
    }

    public func summary(displayName: String) -> String {
        "\(displayName) trekker tilbake tilgangen til cellen \(cellUUID) (\(domain)) for \(subjectUUID). Avtale \(contractUUID)."
    }

    /// Reads a contract this organization's key has signed and describes its
    /// revocation. A contract signed by any other key is refused.
    static func describing(
        contractData: Data,
        organizationAnchorID: String,
        custodianKey: IdentityPublicKeyDescriptor
    ) async throws -> (removal: OrganizationCellRemoval, contract: Contract) {
        guard let contract = try? JSONDecoder().decode(Contract.self, from: contractData) else {
            throw OrganizationCellAccessError.unreadable
        }
        guard let cellUUID = contract.targetCellUUID else { throw OrganizationCellAccessError.contractNotBoundToACell }
        guard OrganizationCellAccess.identity(contract.issuer, holds: custodianKey),
              await contract.verifyCryptographicSignature() else {
            throw OrganizationCellAccessError.contractNotSignedByOrganization
        }
        let removal = OrganizationCellRemoval(
            version: 1,
            organizationAnchorID: organizationAnchorID,
            cellUUID: cellUUID,
            domain: contract.domain,
            subjectUUID: contract.subject.uuid,
            contractUUID: contract.uuid,
            agreementUUID: contract.agreement.uuid
        )
        return (removal, contract)
    }
}

/// A contract or revocation the organization key has signed for a cell, kept
/// with what the approvers approved so a restarted vault can account for it.
public struct OrganizationCellAccessRecord: Codable, Equatable, Sendable {
    /// The journal entry the document was signed under.
    public var sequence: Int
    /// Set for a `cell.admit` entry.
    public var admission: OrganizationCellAdmission?
    /// Set for a `cell.remove` entry.
    public var removal: OrganizationCellRemoval?
    /// The encoded Contract or ContractRevocation.
    public var document: Data

    /// True when this is what the journal entry says was approved and signed:
    /// the description hashes to the approved payload, the document carries
    /// the signature the entry records, verifies under the organization key,
    /// and says what the description says. The agreement's own bytes are not
    /// compared again; cell, domain, subject, grants and duration are.
    func matches(_ entry: OrganizationJournalEntry, custodianKey: IdentityPublicKeyDescriptor) async -> Bool {
        guard sequence == entry.sequence else { return false }
        switch entry.actionClass {
        case OrganizationActionClass.cellAdmit:
            guard let admission, removal == nil,
                  (try? admission.payloadHash()) == entry.payloadHash,
                  let contract = try? JSONDecoder().decode(Contract.self, from: document),
                  OrganizationHashing.sha256(contract.signature ?? Data()) == entry.signatureHash,
                  contract.targetCellUUID == admission.cellUUID,
                  contract.domain == admission.domain,
                  OrganizationCellAccess.identity(contract.subject, holds: admission.subject),
                  OrganizationCellAccess.identity(contract.issuer, holds: custodianKey),
                  contract.agreement.duration == admission.durationSeconds,
                  OrganizationCellAccess.grants(of: contract.agreement) == admission.grants,
                  await contract.verifyCryptographicSignature() else { return false }
            return true
        case OrganizationActionClass.cellRemove:
            guard let removal, admission == nil,
                  (try? removal.payloadHash()) == entry.payloadHash,
                  let revocation = try? JSONDecoder().decode(ContractRevocation.self, from: document),
                  OrganizationHashing.sha256(revocation.signature ?? Data()) == entry.signatureHash,
                  revocation.cellUUID == removal.cellUUID,
                  revocation.domain == removal.domain,
                  revocation.subjectUUID == removal.subjectUUID,
                  revocation.contractUUID == removal.contractUUID,
                  revocation.agreementUUID == removal.agreementUUID,
                  revocation.verify(owner: IdentityLinkProtocolService.identity(from: custodianKey)) else { return false }
            return true
        default:
            return false
        }
    }

    /// When this record took `subjectUUID` out of `cellUUID`, if it did.
    func removalTime(cellUUID: String, subjectUUID: String) -> Date? {
        guard let removal, removal.cellUUID == cellUUID, removal.subjectUUID == subjectUUID,
              let revocation = try? JSONDecoder().decode(ContractRevocation.self, from: document) else { return nil }
        return Date(timeIntervalSince1970: revocation.issuedAt)
    }
}

extension OrganizationRoleCredential {
    /// The credential is exactly what `unsigned` builds for this vault: its
    /// three types and no claim beyond the known fields. A rule that gives one
    /// role only signs nothing else alongside it.
    static func isPlain(_ claim: VCClaim, credentialType: String) -> Bool {
        let known: Set<String> = ["id", Field.organization, Field.role, Field.cohort, Field.validUntil, Field.policyHash]
        return claim.type == ["VerifiableCredential", genericType, credentialType]
            && Set(claim.credentialSubject.keys).isSubset(of: known)
    }
}

enum OrganizationCellAccess {
    static func sortedEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// "keypath:permission", sorted.
    static func grants(of agreement: Agreement) -> [String] {
        agreement.grants.map { "\($0.keypath):\($0.permission.fullPermissionString)" }.sorted()
    }

    /// Same reference and same signing key. The display name does not count.
    static func identity(_ identity: Identity, holds key: IdentityPublicKeyDescriptor) -> Bool {
        guard let own = try? IdentityLinkProtocolService.descriptor(for: identity) else { return false }
        return own.uuid == key.uuid && own.publicKey == key.publicKey
            && own.algorithm == key.algorithm && own.curveType == key.curveType
    }
}
