// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// An Agreement condition: the requester holds a role of a group the node
/// owner lists as trusted for the condition's trust context, and the role
/// is in force and not revoked on a fresh mirrored status list now.
///
/// It carries what the consumer relies on: the group's anchor, the issuer
/// DID that signs for it, the role, if wanted the group's credential type,
/// and the trust context (`trustContextID`) the node owner lists the group
/// for with `trust.list`. It reads the credential the requester presents
/// from the requester's own identity, at `credentialKeypath`
/// (`identity.<path>`).
///
/// Two checks, both needed:
/// 1. `GroupCredentialStatusCheck` with the context's identity as the
///    requester: the group, issuer, subject, role, type, validity and the
///    mirrored list's anchor and revocations.
/// 2. Node trust: the node's TrustedIssuers (`cell:///TrustedIssuers` on
///    the resolver that hosts the target cell), owned by the node owner of
///    that resolver's group host, evaluates the credential for
///    `trustContextID` and answers `trusted`. That holds only while the
///    node owner lists the group's issuer DID for that context, with the
///    context's policy. A consumer's own configuration therefore never
///    makes a group trusted on a node whose owner has not listed it, and a
///    delisting takes effect at the next evaluation, including the re-check
///    before a write (`performIfValid(_:presentedBy:at:write:)`). A target
///    no resolver hosts, a resolver without a group host or without
///    TrustedIssuers, a TrustedIssuers someone else owns, and any answer
///    but `trusted` are `notTrustedByNode`.
///
/// Met only when both pass; every other answer, a keypath that is not the
/// requester's own, an anchor that is not an anchor and a missing trust
/// context is `.unresolved`. Unlike `ProvedClaimCondition` it also
/// compares the mirrored list's anchor with the trusted one.
///
/// A template that admits automatically on it admits for as long as the
/// contract runs. A write that relies on the role checks again right
/// before it, with this condition's `performIfValid(_:presentedBy:at:write:)`:
/// both checks again, so a revocation and a delisting both stop the write.
/// `GroupCredentialStatusCheck.performIfValid` alone does not ask the node's
/// TrustedIssuers and does not see a delisting.
///
/// Encoded in an Agreement as condition type `groupRole`. The design's
/// first draft listed "no new Agreement condition type" as a non-goal; this
/// one is kept because it is the per-operation check consumers need, and
/// it adds no trust of its own: it is bound to the node's TrustedIssuers.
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
    /// The TrustedIssuers context the node owner lists the group for with
    /// `trust.list`. Required: an Agreement that carries no context does not
    /// decode.
    public var trustContextID: String

    public init(
        name: String,
        anchor: GroupAnchor,
        issuerDID: String,
        role: String,
        credentialType: String? = nil,
        credentialKeypath: String,
        trustContextID: String
    ) {
        self.uuid = UUID().uuidString
        self.name = name
        self.organizationAnchorID = anchor.id
        self.issuerDID = issuerDID
        self.role = role
        self.credentialType = credentialType
        self.credentialKeypath = credentialKeypath
        self.trustContextID = trustContextID
    }

    /// Why the condition can never be met as written, as a fixed code, or
    /// nil when it names a group, an issuer, a role, a keypath of the
    /// requester's own and a trust context. A condition with a fault is no
    /// authorization: a template does not admit automatically on it.
    public var fault: GroupRoleConditionFault? {
        guard (try? GroupAnchor(validating: organizationAnchorID)) != nil else { return .invalidAnchor }
        guard issuerDID.hasPrefix("did:key:"), issuerDID.count > "did:key:".count else { return .issuerNotDIDKey }
        guard role.isEmpty == false else { return .roleMissing }
        // The id as given, not trimmed: a role is a `GroupIdentifier`.
        guard GroupIdentifier.isValid(role) else { return .roleInvalid }
        guard credentialPath != nil else { return .keypathNotRequesters }
        guard trustContextID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            return .trustContextMissing
        }
        return nil
    }

    /// What the condition requires, or nil when it has a `fault`.
    public var requirement: GroupRoleRequirement? {
        guard fault == nil, let anchor = try? GroupAnchor(validating: organizationAnchorID) else {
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
        let status = await GroupCredentialStatusCheck.check(
            presented, in: context, requirement: requirement, registry: registry, now: now)
        guard status.isValid, let credential = GroupCredentialStatusCheck.credential(from: presented) else {
            return status
        }
        guard await nodeTrusts(credential, requester: requester, context: context) else {
            return GroupCredentialStatus(
                decision: .notTrustedByNode, sequence: status.sequence, age: status.age,
                credentialID: status.credentialID, checkedAt: status.checkedAt)
        }
        return status
    }

    /// Checks the credential right before a write, as the condition does
    /// at admission, and runs `write` only when both checks pass: the
    /// group's check (`GroupCredentialStatusCheck`), and the trust of the
    /// node that hosts `target` for `trustContextID`. A write on an
    /// admission by this condition uses this, not
    /// `GroupCredentialStatusCheck.performIfValid`, which does not ask the
    /// node's TrustedIssuers and so does not see a delisting.
    ///
    /// The order: the group's check, then the node's trust, then the
    /// group's check again with `write` inside the registry's fence, so no
    /// status list can land between that decision and the end of `write`.
    /// The node's trust is asked before the fence, as its own `await`; a
    /// delisting that lands while that answer is on its way is in force
    /// from the next check.
    ///
    /// `target` is the cell that writes (normally `self` in its own
    /// intercept); `requester` is the identity the caller has already
    /// authenticated for this call. `write` runs synchronously in the
    /// caller's own isolation and must not wait for anything.
    ///
    /// Throws `GroupCredentialNotValid` with the decision when the role is
    /// not good to act on (`notTrustedByNode` when the node does not trust
    /// the group for the context, `notARoleCredential` for a condition with
    /// a `fault`); `write` was then not run. An error `write` throws is
    /// rethrown.
    public func performIfValid<T>(
        _ credential: VCClaim,
        presentedBy requester: Identity,
        at target: GeneralCell,
        registry: CredentialStatusRegistry = .shared,
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge,
        isolation: isolated (any Actor)? = #isolation,
        _ write: (GroupCredentialStatus) throws -> T
    ) async throws -> T {
        guard let requirement else {
            throw GroupCredentialNotValid(status: GroupCredentialStatus(decision: .notARoleCredential, checkedAt: Date()))
        }
        let status = await GroupCredentialStatusCheck.check(
            credential, presentedBy: requester, requirement: requirement, registry: registry, maximumAge: maximumAge)
        guard status.isValid else { throw GroupCredentialNotValid(status: status) }
        guard await nodeTrusts(credential, requester: requester, target: target) else {
            throw GroupCredentialNotValid(status: GroupCredentialStatus(
                decision: .notTrustedByNode, sequence: status.sequence, age: status.age,
                credentialID: status.credentialID, checkedAt: status.checkedAt))
        }
        return try await GroupCredentialStatusCheck.performIfValid(
            credential, presentedBy: requester, requirement: requirement,
            registry: registry, maximumAge: maximumAge, isolation: isolation, write)
    }

    private func nodeTrusts(_ credential: VCClaim, requester: Identity, context: ConnectContext) async -> Bool {
        guard let target = (try? await context.target) as? GeneralCell else { return false }
        return await nodeTrusts(credential, requester: requester, target: target)
    }

    /// True only when the TrustedIssuers of the node that hosts `target`,
    /// owned by that node's owner, evaluates `credential` as `trusted` for
    /// `trustContextID`, with the condition's issuer DID as the issuer. The
    /// node owner is the one the resolver's group host names, as
    /// `trust.list` requires; a resolver without a group host has none.
    private func nodeTrusts(_ credential: VCClaim, requester: Identity, target: GeneralCell) async -> Bool {
        let contextID = trustContextID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let resolver = target.owningResolver,
              let nodeOwnerKey = resolver.groupTable.hostContext?.nodeOwnerKey,
              let found = try? await resolver.cellAtEndpoint(
                endpoint: TrustedIssuerEvaluationReceipt.verifierEndpoint, requester: requester),
              let issuers = found as? TrustedIssuerCell,
              let issuersOwner = try? IdentityLinkProtocolService.descriptor(for: issuers.storedOwnerIdentity),
              GroupKeyMaterial.same(issuersOwner, nodeOwnerKey),
              let requesterDID = try? requester.did(),
              let data = try? JSONEncoder().encode(credential),
              let candidate = try? JSONDecoder().decode(Object.self, from: data) else {
            return false
        }
        let answer = try? await issuers.set(keypath: "trustedIssuers.evaluate", value: .object([
            "issuerId": .string(issuerDID),
            "contextId": .string(contextID),
            "requesterId": .string(requesterDID),
            "candidateVc": .object(candidate),
        ]), requester: requester)
        guard case .object(let body)? = answer,
              body["issuerId"] == .string(issuerDID), body["contextId"] == .string(contextID),
              body["decision"] == .string("trusted") else {
            return false
        }
        return true
    }

    public func resolve(context: ConnectContext) async {}
}

/// Why a `GroupRoleCondition` can never be met as written. The raw values
/// are the verdicts of the `group.role-condition` interop fixtures.
public enum GroupRoleConditionFault: String, Equatable, Sendable, CaseIterable {
    case invalidAnchor = "invalid_anchor"
    case issuerNotDIDKey = "issuer_not_did_key"
    case roleMissing = "role_missing"
    /// The role is not a `GroupIdentifier` (ASCII `[a-z0-9-]`, fixed length).
    case roleInvalid = "role_invalid"
    case keypathNotRequesters = "keypath_not_requesters"
    case trustContextMissing = "trust_context_missing"
}
