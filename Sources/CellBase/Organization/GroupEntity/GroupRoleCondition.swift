// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// An Agreement condition: the requester holds a role of a group the
/// consumer trusts, and the role is in force and not revoked on a fresh
/// mirrored status list now.
///
/// It carries what the consumer trusts: the group's anchor, the issuer DID
/// that signs for it, the role and, if wanted, the group's credential type.
/// It reads the credential the requester presents from the requester's own
/// identity, at `credentialKeypath` (`identity.<path>`), and runs
/// `GroupCredentialStatusCheck` on it with the context's identity as the
/// requester. Met only when the check answers `valid`; every other answer,
/// a keypath that is not the requester's own, and an anchor that is not an
/// anchor, is `.unresolved`. Unlike `ProvedClaimCondition` it compares the
/// mirrored list's anchor with the trusted one, and needs no TrustedIssuers
/// policy.
///
/// A template that admits automatically on it admits for as long as the
/// contract runs. A write that relies on the role checks again right
/// before it, with `GroupCredentialStatusCheck.performIfValid`.
public struct GroupRoleCondition: Equatable, Codable, Condition {
    public var uuid: String
    public var name: String
    /// `GroupAnchor.id` of the trusted group.
    public var organizationAnchorID: String
    /// did:key of the custodian key that signs the group's credentials.
    public var issuerDID: String
    /// `credentialSubject.role` must be exactly this.
    public var role: String
    /// When set, the credential's `type` must contain it.
    public var credentialType: String?
    /// Where the requester's credential is read: `identity.<path>` on the
    /// requester's own identity.
    public var credentialKeypath: String

    public init(
        name: String,
        anchor: GroupAnchor,
        issuerDID: String,
        role: String,
        credentialType: String? = nil,
        credentialKeypath: String
    ) {
        self.uuid = UUID().uuidString
        self.name = name
        self.organizationAnchorID = anchor.id
        self.issuerDID = issuerDID
        self.role = role
        self.credentialType = credentialType
        self.credentialKeypath = credentialKeypath
    }

    /// What the condition requires, or nil when it names no group, issuer,
    /// role or keypath it can check.
    public var requirement: GroupRoleRequirement? {
        guard let anchor = try? GroupAnchor(validating: organizationAnchorID),
              issuerDID.hasPrefix("did:key:"),
              role.isEmpty == false,
              credentialPath != nil else {
            return nil
        }
        let type = credentialType?.trimmingCharacters(in: .whitespacesAndNewlines)
        return GroupRoleRequirement(
            anchor: anchor, issuerDID: issuerDID, role: role,
            credentialType: (type?.isEmpty ?? true) ? nil : type)
    }

    /// The path under the requester's identity, or nil when the keypath is
    /// not one.
    var credentialPath: String? {
        let keypath = credentialKeypath.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefix = "identity."
        guard keypath.hasPrefix(prefix), keypath.count > prefix.count else { return nil }
        return String(keypath.dropFirst(prefix.count))
    }

    public func isMet(context: ConnectContext) async -> ConditionState {
        await status(context: context).conditionState
    }

    /// The check behind `isMet`, with its reason.
    public func status(
        context: ConnectContext,
        registry: CredentialStatusRegistry = .shared,
        now: Date = Date()
    ) async -> GroupCredentialStatus {
        guard let requirement, let path = credentialPath else {
            return GroupCredentialStatus(decision: .notARoleCredential, checkedAt: now)
        }
        guard let requester = context.identity else {
            return GroupCredentialStatus(decision: .subjectMismatch, checkedAt: now)
        }
        let presented = try? await requester.get(keypath: path, requester: requester)
        return await GroupCredentialStatusCheck.check(
            presented, in: context, requirement: requirement, registry: registry, now: now)
    }

    public func resolve(context: ConnectContext) async {}
}
