// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.gruppeeid-celle.membership-changes-by-rule
// purpose://candidate.gruppeeid-celle.survives-members-leaving
//
// Who the owners are has so far changed only through `policy.amend`, under the
// amendment rule. An informal group needs owners to come and go more easily
// than its rules change: an inviter lets a new owner in, an owner leaves on
// their own. These are owner changes. An owner change is still a new policy
// version in the same hash chain, but it may differ from the version it
// replaces in exactly one owner and nothing else, and it is valid only under
// a rule that names its action class. A policy that names none of them (every
// policy written before this) accepts no owner change and behaves as before.

public extension OrganizationActionClass {
    /// Add one owner. The rules stay as they are.
    static let ownerAdd = "owner.add"
    /// Take one owner out. The rules stay as they are.
    static let ownerRemove = "owner.remove"
    /// One owner takes themselves out. Approved by that owner alone.
    static let ownerLeave = "owner.leave"
    /// Sign an agreement that lets a subject into a cell the organization owns.
    static let cellAdmit = "cell.admit"
    /// Sign the revocation of such an agreement.
    static let cellRemove = "cell.remove"

    static let ownerActions = [ownerAdd, ownerRemove, ownerLeave]
    static let cellActions = [cellAdmit, cellRemove]
}

public extension GovernancePolicy {
    /// The next version with `owner` added as a member whose only role is owner.
    func addingOwner(_ owner: IdentityPublicKeyDescriptor, validFrom: String) throws -> GovernancePolicy {
        var next = self
        next.version = version + 1
        next.previousPolicyHash = try policyHash()
        next.members.append(OrganizationMember(identity: owner, roles: [.owner], validFrom: validFrom))
        return next
    }

    /// The next version without the member `owner`.
    func removingOwner(_ owner: IdentityPublicKeyDescriptor) throws -> GovernancePolicy {
        var next = self
        next.version = version + 1
        next.previousPolicyHash = try policyHash()
        next.members.removeAll { $0.identity == owner }
        return next
    }
}

enum OwnerChange {
    /// Same reference and same key. A display name does not make two people.
    static func same(_ a: IdentityPublicKeyDescriptor, _ b: IdentityPublicKeyDescriptor) -> Bool {
        a.uuid == b.uuid && a.publicKey == b.publicKey && a.algorithm == b.algorithm && a.curveType == b.curveType
    }

    /// Name, reference and key of a party, for a summary. Name and reference
    /// are whatever the proposer wrote; only the key cannot be chosen to look
    /// like somebody else's, so it is always printed.
    static func label(_ identity: IdentityPublicKeyDescriptor) -> String {
        let key = (try? IdentityLinkProtocolService.did(for: identity)) ?? "nøkkel kan ikke vises"
        return "\(identity.displayName ?? "uten navn") (\(identity.uuid), \(key))"
    }

    /// What the approver is shown, built from the two policies only.
    static func summary(replacing current: GovernancePolicy, with next: GovernancePolicy, actionClass: String) -> String {
        func label(_ member: OrganizationMember) -> String { OwnerChange.label(member.identity) }
        let added = next.members.filter { member in
            current.members.contains(where: { $0.identity.uuid == member.identity.uuid }) == false
        }.map(label)
        let removed = current.members.filter { member in
            next.members.contains(where: { $0.identity.uuid == member.identity.uuid }) == false
        }.map(label)
        var parts = ["Policy v\(current.version) → v\(next.version), \(actionClass)."]
        if added.isEmpty == false { parts.append("Ny eier: \(added.joined(separator: ", ")).") }
        if removed.isEmpty == false { parts.append("Eier ut: \(removed.joined(separator: ", ")).") }
        return parts.joined(separator: " ")
    }

    /// Fails closed. `next` is `current` with one owner added last, or one
    /// owner taken out, and nothing else changed. The caller has already
    /// checked version, predecessor hash and that the proposal names `next`.
    static func verify(replacing current: GovernancePolicy, with next: GovernancePolicy, bundle: ApprovalBundle) throws {
        var rest = next
        rest.version = current.version
        rest.previousPolicyHash = current.previousPolicyHash
        rest.members = current.members
        guard rest == current else { throw GovernancePolicyChainError.ownerChangeAltersPolicy }

        let before = current.members
        let after = next.members
        switch bundle.proposal.actionClass {
        case OrganizationActionClass.ownerAdd:
            guard after.count == before.count + 1,
                  Array(after.dropLast()) == before,
                  let added = after.last,
                  added.roles == [.owner],
                  before.contains(where: {
                      $0.identity.uuid == added.identity.uuid || $0.identity.publicKey == added.identity.publicKey
                  }) == false else {
                throw GovernancePolicyChainError.ownerChangeNotOneOwner
            }
            let formatter = ISO8601DateFormatter()
            guard added.validUntil == nil,
                  let from = formatter.date(from: added.validFrom),
                  let proposed = formatter.date(from: bundle.proposal.createdAt),
                  from <= proposed else {
                throw GovernancePolicyChainError.newOwnerValidityRefused(added.identity.uuid)
            }
        case OrganizationActionClass.ownerRemove, OrganizationActionClass.ownerLeave:
            let gone = before.filter { after.contains($0) == false }
            guard gone.count == 1, let removed = gone.first,
                  removed.roles == [.owner],
                  after == before.filter({ $0 != removed }) else {
                throw GovernancePolicyChainError.ownerChangeNotOneOwner
            }
            if bundle.proposal.actionClass == OrganizationActionClass.ownerLeave {
                guard bundle.approvals.isEmpty == false,
                      bundle.approvals.allSatisfy({ OwnerChange.same($0.approver, removed.identity) }) else {
                    throw GovernancePolicyChainError.leaverMustApproveAlone(removed.identity.uuid)
                }
            }
        default:
            throw GovernancePolicyChainError.proposalIsNotAnAmendment(bundle.proposal.actionClass)
        }
    }
}
