// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Purpose access-in-agreement (iteration 6).
//
// What the group's membership cell asks of the group cell. The membership
// cell has a template of its own; its condition decides who reaches its
// keys. The proposals it makes and the decisions it records are kept in the
// group cell's log and signed by the same vault, so the group has one log
// and one journal.
//
// Nothing here is a key. These functions are reached only from the
// membership cell the host recorded for this group, in this module, and
// every one checks that again: the caller is the recorded membership cell,
// owned by the group cell's own owner. The requester is checked again inside
// the gate against the policy in force at that moment: a member of it with
// a role a rule for `membership.*` names, and for each action a role a rule
// deciding that action requires.

/// The requester is not, or no longer, a member the membership cell lets
/// in. The membership cell answers it as a missing Agreement.
struct GroupMembershipCallDenied: Error, Equatable {}

extension GroupEntityCell {
    /// The member the membership cell's condition lets in: a member of the
    /// policy in force while the group is ready, holding a role a rule for
    /// `membership.*` names. nil in every other phase.
    func membershipMember(_ presented: IdentityPublicKeyDescriptor, view: VaultView) -> OrganizationMember? {
        guard phase(view) == .ready, let ledger = view.ledger else { return nil }
        return ledger.policy.membershipCellMember(presented)
    }

    /// True when `caller` is the membership cell the host recorded for this
    /// group cell's group, owned by this cell's own owner.
    private func isRecordedMembershipCell(_ caller: GroupMembershipCell, _ bound: Bound) -> Bool {
        guard let recorded = bound.entry.state.membershipCellUUID, recorded == caller.uuid,
              let mine = storedOwnerIdentity.signingPublicKeyFingerprint,
              caller.storedOwnerIdentity.uuid == storedOwnerIdentity.uuid,
              caller.storedOwnerIdentity.signingPublicKeyFingerprint == mine else {
            return false
        }
        return true
    }

    /// The membership cell's condition for `presented`, as of now. The
    /// caller has proven the requester's key control.
    func admitsToMembershipCell(_ presented: IdentityPublicKeyDescriptor, caller: GroupMembershipCell) async -> Bool {
        let view = await startedView()
        guard let bound = view.bound, isRecordedMembershipCell(caller, bound) else { return false }
        return membershipMember(presented, view: view) != nil
    }

    /// True when the group, ready, has issued a credential (revoked or not)
    /// whose subject is `presented`'s key: a requester `credentials.mine`
    /// answers with at least one credential. Asked only by the membership
    /// cell the host recorded.
    func holdsCredential(_ presented: IdentityPublicKeyDescriptor, caller: GroupMembershipCell) async -> Bool {
        let view = await startedView()
        guard let bound = view.bound, isRecordedMembershipCell(caller, bound),
              phase(view) == .ready, let ledger = view.ledger,
              let did = try? IdentityLinkProtocolService.identity(from: presented).did() else {
            return false
        }
        return ledger.credentials.contains { credential in
            if case .string(let subject)? = credential.credentialSubject["id"] { return subject == did }
            return false
        }
    }

    /// The holder's own roles, as `credentials.mine` gives them in its
    /// `state`, for the membership cell the host recorded. Nothing else of
    /// `credentials.mine` (the credentials themselves) is passed on.
    func holderState(_ presented: IdentityPublicKeyDescriptor, caller: GroupMembershipCell) async throws -> ValueType {
        let view = await startedView()
        guard let bound = view.bound, isRecordedMembershipCell(caller, bound) else {
            throw GroupMembershipCallDenied()
        }
        guard case .object(let mine) = try await credentialsMine(presented),
              let state = mine[CredentialField.state] else {
            throw GroupMembershipCallDenied()
        }
        return state
    }

    /// Runs `body` inside the gate for a call the membership cell makes for
    /// `requester`. The binding, the caller and the requester are checked
    /// again here, against the vault as it is now. A mutation is refused
    /// while the group is stopped, and settles what waits first, as every
    /// mutation of the group cell does.
    func membershipCall(
        from caller: GroupMembershipCell,
        requester: Identity,
        payload: Object?,
        mutation: Bool,
        _ body: (VaultView) async throws -> ValueType
    ) async throws -> ValueType {
        try await withGate {
            let view = await vaultView(await binding())
            guard let bound = view.bound, isRecordedMembershipCell(caller, bound) else {
                throw GroupEntityCellError.notReady(.groupBindingMismatch)
            }
            if let payload, let stated = payload[Self.purposeField] {
                guard case .string(let purpose) = stated,
                      GroupMembershipContract.acceptedPurposes(prefix: bound.definition.purposePrefix).contains(purpose) else {
                    throw GroupEntityCellError.refused("purpose_unknown")
                }
            }
            startInsideGate(view)
            // The policy can have changed while this call waited.
            guard let presented = Self.presented(requester), membershipMember(presented, view: view) != nil else {
                throw GroupMembershipCallDenied()
            }
            if mutation {
                guard view.stopped == false else {
                    throw GroupEntityCellError.stopped
                }
            }
            sweep(view)
            if mutation {
                await settle(view)
            }
            return try await body(view)
        }
    }

    // MARK: Proposing

    /// Proposes to admit a member: a membership credential for the subject
    /// with the policy's member role, until `validUntil`. The vault sets the
    /// role; the payload names none.
    func proposeMembershipAdmission(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        let (ledger, bound) = try ready(view)
        typealias Action = OrganizationVaultCell.ActionField
        let started = try proposalRequest(kind: OrganizationActionClass.membershipAdmit, requester: requester, view: view)
        var request = started.request
        let subject = try await Self.roleSubject(payload, requester: requester, bound: bound)
        let typed = try Self.text(payload, ProposalField.validUntil)
        guard let validUntil = Self.validUntilISO(typed, bound: bound) else {
            throw GroupEntityCellError.invalidPayload("validUntil_invalid")
        }
        request[Action.subject] = .data(try Self.jsonData(subject))
        request[Action.validUntil] = .string(validUntil)
        return try await proposeThroughVault(
            request, proposer: started.proposer, recipient: subject, requester: requester, ledger: ledger, bound: bound)
    }

    /// Proposes to revoke membership credentials. The vault refuses any id
    /// that is not a membership credential it issued.
    func proposeMembershipRevocation(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        let (ledger, bound) = try ready(view)
        typealias Action = OrganizationVaultCell.ActionField
        let started = try proposalRequest(kind: OrganizationActionClass.membershipRevoke, requester: requester, view: view)
        var request = started.request
        guard case .list(let values)? = payload[ProposalField.credentialIDs], values.isEmpty == false else {
            throw GroupEntityCellError.invalidPayload("\(ProposalField.credentialIDs)_missing")
        }
        request[Action.credentialIDs] = .list(values)
        return try await proposeThroughVault(
            request, proposer: started.proposer, recipient: nil, requester: requester, ledger: ledger, bound: bound)
    }

    // MARK: Deciding

    /// The record of a membership proposal. Any other proposal is unknown to
    /// the membership cell, whatever its id.
    private func membershipRecord(_ payload: Object) throws -> GroupProposalRecord {
        let proposalID = try Self.text(payload, ProposalField.proposalID)
        guard let record = read({ $0.log.records }).first(where: { $0.proposal.proposalID == proposalID }),
              GroupMembershipContract.actionClasses.contains(record.proposal.actionClass) else {
            throw GroupEntityCellError.refused("proposal_unknown")
        }
        return record
    }

    func issueMembershipChallenge(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        _ = try ready(view)
        _ = try membershipRecord(payload)
        return try await issueChallenge(payload, requester: requester, view: view)
    }

    func decideMembership(
        _ payload: Object,
        requester: Identity,
        view: VaultView,
        decision: OrganizationApprovalDecision
    ) async throws -> ValueType {
        _ = try ready(view)
        _ = try membershipRecord(payload)
        return try await decide(payload, requester: requester, view: view, decision: decision)
    }

    // MARK: Reading

    static var membershipProposalsSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.records] = ExploreContract.schema(
                type: "list",
                description: "The requester's own membership proposals that wait: proposalID, proposalHash, kind, summary, summaryFingerprint, expiresAt, approvals.")
        }, requiredKeys: [ProposalField.records])
    }

    /// The membership proposals `requester` made that wait. Nobody else's.
    func membershipProposalsValue(requester: Identity, view: VaultView) throws -> ValueType {
        let (ledger, bound) = try ready(view)
        guard let presented = Self.presented(requester) else {
            throw GroupMembershipCallDenied()
        }
        var rows = ValueTypeList()
        for record in read({ $0.log.records }) where record.status == .pending
            && GroupMembershipContract.actionClasses.contains(record.proposal.actionClass)
            && GroupKeyMaterial.same(record.proposal.proposer, presented) {
            guard let hash = try? record.proposal.proposalHash() else { continue }
            let summary = summaryText(
                record.proposal.payloadSummary, payloadJSON: record.payloadJSON, proposal: record.proposal,
                ledger: ledger, bound: bound, own: record.recipient)
            rows.append(.object(GroupEntitySchema.object {
                $0[ProposalField.proposalID] = .string(record.proposal.proposalID)
                $0[ProposalField.proposalHash] = .string(hash.base64EncodedString())
                $0[ProposalField.kind] = .string(record.proposal.actionClass)
                $0[ProposalField.summary] = .string(summary.display)
                $0[ProposalField.summaryFingerprint] = .string(summary.fingerprint)
                $0[ProposalField.expiresAt] = .string(record.proposal.expiresAt)
                $0["approvals"] = .integer(record.approvals.filter { $0.decision == .approve }.count)
            }))
        }
        return .object([ProposalField.records: .list(rows)])
    }
}
