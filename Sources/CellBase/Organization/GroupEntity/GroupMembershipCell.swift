// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

// Purpose access-in-agreement (iteration 6).
//
// The cell a group's moderators admit and remove members through. The
// group cell stays the owners' cell: its template and its condition are not
// changed by this one.
//
// Access is by Agreement only. The template grants the keys to propose,
// approve and reject `membership.admit` and `membership.revoke`, to read
// the requester's own proposals that wait, and to read the requester's own
// roles (`state`, the holder's surface «Mine roller», label `myRole`). Its
// one condition is the cell's own answer to "is this requester, proving its
// key, a moderator or a holder" (`admission.agreement`). Each key asks again
// for itself at every access: a moderator key whether the requester is a
// member of the policy in force with a role a rule for `membership.*` names
// (`GovernancePolicy.membershipCellMember`), `state` whether the group
// issued a credential to the requester's key. So a holder reaches no
// moderator key, and `state` tells anyone no more than the group cell's
// open `credentials.mine` tells the same requester. A role grants nothing
// by its name, and no lookup grants anything: what a role may reach is what
// the Agreements that accept it grant. The cell owner's own proof opens no
// key here.
//
// Two layers: this condition decides who reaches the cell's keys; the
// signing rule in the vault decides whether the group acts. The cell keeps
// nothing of its own. It sends its proposals and decisions to the group
// cell, which keeps them in the group's one log and has the group's vault
// sign them. Before every call it checks that what its resolver holds at the
// group cell's name is the group cell the host recorded, owned by its own
// owner, and the group cell checks that the caller is the membership cell the
// host recorded.
//
// The host registers the cell for each group beside the group cell, with the
// same owner identity (design decision 2), and again at every start: it
// holds no state and is in no ledger. A surface for moderators is new
// appearance and is not built before its image is approved (G1-GUI). The
// holder's «Mine roller» is approved (G1-GUI, `min-rolle.v2.json`) and reads
// `state` by the label `myRole`: `GroupSurfaceConfiguration.make(.myRoles,
// for:)` builds it, bound by `myRoleReference`.

public final class GroupMembershipCell: GeneralCell {
    /// The template's only condition: the cell's own answer to "is this
    /// requester a member the membership cell lets in".
    static let admissionCondition = LookupCondition(
        keypath: "target.\(GroupMembershipContract.admissionAgreement)",
        expectedValue: .bool(true)
    )

    static let implementedReadKeys: [String] = GroupMembershipContract.readKeys
    static let implementedWriteKeys: [String] = GroupMembershipContract.writeKeys

    public required init(owner: Identity) async {
        await super.init(owner: owner)
    }

    public required init(from decoder: Decoder) throws {
        try super.init(from: decoder)
    }

    // MARK: Start

    public override func installCellRuntimeBindingsForAccess() async throws {
        let owner = storedOwnerIdentity
        agreementAdmissionPolicy = .automaticWhenConditionsMet
        agreementTemplate.conditions = [Self.admissionCondition]
        var grants: [Grant] = []
        for key in Self.implementedReadKeys {
            grants.append(Grant("Read \(key) of the group's membership", keypath: key, permission: "r---"))
        }
        for key in Self.implementedWriteKeys {
            grants.append(Grant("Act on the group's membership through \(key)", keypath: key, permission: "-w--"))
        }
        agreementTemplate.grants = grants
        // An identity linked to the cell owner must not pass as the owner.
        await IdentityLinkRegistry.shared.markOrganization(ownerUUID: owner.uuid, machineIdentityUUIDs: [])
        await setupKeys(owner: owner)
    }

    // MARK: The group cell

    /// The group cell of this cell's group, found now. Nothing the cell has
    /// stored takes part: the group is the one the cell's proven owner key
    /// is filed under, the host must have recorded this cell as its
    /// membership cell, and what answers at the group cell's name must be
    /// the group cell the host recorded, owned by this cell's own owner.
    func groupCell() async -> GroupEntityCell? {
        guard let resolver = owningResolver,
              let context = resolver.groupTable.hostContext,
              let fingerprint = storedOwnerIdentity.signingPublicKeyFingerprint,
              (try? await requireSigningOwner(in: context.identityVault)) != nil,
              let entry = resolver.groupTable.entry(forOwnerKeyFingerprint: fingerprint),
              entry.state.refusal == nil,
              let recorded = entry.state.membershipCellUUID, recorded == uuid,
              let owner = try? IdentityLinkProtocolService.descriptor(for: storedOwnerIdentity),
              GroupKeyMaterial.same(owner, entry.definition.cellOwnerKey),
              let groupUUID = entry.state.groupCellUUID,
              let group = await resolver.liveNamedCell(named: entry.definition.names.group) as? GroupEntityCell,
              group.uuid == groupUUID, group.uuid != uuid,
              group.storedOwnerIdentity.uuid == storedOwnerIdentity.uuid,
              group.storedOwnerIdentity.signingPublicKeyFingerprint == fingerprint else {
            return nil
        }
        return group
    }

    // MARK: Access

    /// Open before an Agreement exists: the probe the condition reads.
    public override func validateCellSpecificAccess(
        _ requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> Bool {
        requestedAccess == "r---" && GroupMembershipContract.openKeys.contains(keypath)
    }

    /// True when the requester proves control of its key and is a member
    /// of the policy in force with a role a rule for `membership.*` names.
    /// False in every other case, the cell owner included.
    func isAdmitted(_ requester: Identity) async -> Bool {
        guard let presented = GroupEntityCell.presented(requester),
              await verifyRequesterIdentityControl(requester),
              let group = await groupCell() else {
            return false
        }
        return await group.admitsToMembershipCell(presented, caller: self)
    }

    /// True only for a requester the condition admits, acting through a
    /// signed contract. The cell owner's own proof does not pass.
    func admittedDecision(
        _ access: String,
        at key: String,
        for requester: Identity
    ) async -> (allowed: Bool, decision: CellAuthorizationDecision) {
        let decision = await authorizationDecision(requestedAccess: access, at: key, for: requester)
        guard decision.allowed, decision.path == .signedContract else {
            return (false, decision)
        }
        return (await isAdmitted(requester), decision)
    }

    /// True when the requester proves control of its key and the group has
    /// issued a credential to that key, revoked or not: the holder
    /// `credentials.mine` answers. False in every other case, and while the
    /// group is not ready.
    func isHolder(_ requester: Identity) async -> Bool {
        guard let presented = GroupEntityCell.presented(requester),
              await verifyRequesterIdentityControl(requester),
              let group = await groupCell() else {
            return false
        }
        return await group.holdsCredential(presented, caller: self)
    }

    /// The template's condition: a moderator or a holder.
    func meetsAgreementCondition(_ requester: Identity) async -> Bool {
        if await isAdmitted(requester) { return true }
        return await isHolder(requester)
    }

    func agreementRequired(_ decision: CellAuthorizationDecision) -> CellAuthorizationError {
        .denied(CellAuthorizationDecision(
            allowed: false,
            path: .deniedNoGrant,
            reason: "A moderator's Agreement with the group's membership cell is required",
            request: decision.request,
            reasonCode: "agreement_required"
        ))
    }

    /// The flow is granted to nobody.
    public override func flow(requester: Identity) async throws -> AnyPublisher<FlowElement, Error> {
        throw StreamState.denied
    }

    // MARK: Keys

    private func setupKeys(owner: Identity) async {
        await registerExploreContract(
            requester: owner,
            key: GroupMembershipContract.admission,
            method: .get,
            returns: ExploreContract.schema(type: "bool"),
            permissions: ["r---"],
            description: .string("True when the requester proves control of its key and is a member of the group's policy with a role a rule for membership.* names.")
        )
        await addInterceptForGet(requester: owner, key: GroupMembershipContract.admission) { [weak self] _, requester in
            guard let self else { return .bool(false) }
            return .bool(await self.isAdmitted(requester))
        }

        await registerExploreContract(
            requester: owner,
            key: GroupMembershipContract.admissionAgreement,
            method: .get,
            returns: ExploreContract.schema(type: "bool"),
            permissions: ["r---"],
            description: .string("The template's condition: true when the requester proves control of its key and is a moderator (admission.admitted) or holds a credential the group issued to that key.")
        )
        await addInterceptForGet(requester: owner, key: GroupMembershipContract.admissionAgreement) { [weak self] _, requester in
            guard let self else { return .bool(false) }
            return .bool(await self.meetsAgreementCondition(requester))
        }

        await registerExploreContract(
            requester: owner,
            key: GroupMembershipContract.state,
            method: .get,
            returns: GroupEntityCell.holderStateSchema,
            permissions: ["r---"],
            description: .string("The requester's own roles as the holder reads them (the holder's surface, label myRole): the state of the group cell's credentials.mine. Agreement required, and a credential the group issued to the requester's key.")
        )
        await addInterceptForGet(requester: owner, key: GroupMembershipContract.state) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            let decision = await self.authorizationDecision(
                requestedAccess: "r---", at: GroupMembershipContract.state, for: requester)
            guard decision.allowed, decision.path == .signedContract,
                  await self.isHolder(requester),
                  let presented = GroupEntityCell.presented(requester),
                  let group = await self.groupCell() else {
                return .string("denied")
            }
            do {
                return try await group.holderState(presented, caller: self)
            } catch {
                return .string("denied")
            }
        }

        await registerExploreContract(
            requester: owner,
            key: GroupMembershipContract.proposalsMine,
            method: .get,
            returns: GroupEntityCell.membershipProposalsSchema,
            permissions: ["r---"],
            description: .string("The requester's own membership proposals that wait. Moderator Agreement required.")
        )
        await addInterceptForGet(requester: owner, key: GroupMembershipContract.proposalsMine) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.admittedDecision("r---", at: GroupMembershipContract.proposalsMine, for: requester).allowed,
                  let group = await self.groupCell() else {
                return .string("denied")
            }
            do {
                return try await group.membershipCall(from: self, requester: requester, payload: nil, mutation: false) { view in
                    try group.membershipProposalsValue(requester: requester, view: view)
                }
            } catch is GroupMembershipCallDenied {
                return .string("denied")
            }
        }

        let challengeInput = GroupEntityCell.challengeInputSchema
        let decideInput = GroupEntityCell.decideInputSchema
        await registerMutation(
            owner: owner,
            key: GroupMembershipContract.admitPropose,
            input: Self.admitInputSchema,
            returns: GroupEntityCell.createResultSchema,
            description: "Proposes to admit a member: a membership credential with the policy's member role. Nothing is signed."
        ) { group, payload, requester, view in
            try await group.proposeMembershipAdmission(payload, requester: requester, view: view)
        }
        await registerMutation(
            owner: owner,
            key: GroupMembershipContract.revokePropose,
            input: Self.revokeInputSchema,
            returns: GroupEntityCell.createResultSchema,
            description: "Proposes to revoke membership credentials. Nothing is signed."
        ) { group, payload, requester, view in
            try await group.proposeMembershipRevocation(payload, requester: requester, view: view)
        }
        await registerMutation(
            owner: owner,
            key: GroupMembershipContract.proposalChallenge,
            input: challengeInput,
            returns: GroupEntityCell.challengeResultSchema,
            description: "Issues the single-use nonce the requester's own decision on one membership proposal must answer. Valid for two minutes."
        ) { group, payload, requester, view in
            try await group.issueMembershipChallenge(payload, requester: requester, view: view)
        }
        await registerMutation(
            owner: owner,
            key: GroupMembershipContract.proposalApprove,
            input: decideInput,
            returns: GroupEntityCell.decideResultSchema,
            description: "Records the requester's own approval of a membership proposal, made with fresh authentication over the issued challenge. The vault signs when the policy's rule is met."
        ) { group, payload, requester, view in
            try await group.decideMembership(payload, requester: requester, view: view, decision: .approve)
        }
        await registerMutation(
            owner: owner,
            key: GroupMembershipContract.proposalReject,
            input: decideInput,
            returns: GroupEntityCell.decideResultSchema,
            description: "Records the requester's own rejection of a membership proposal, made with fresh authentication over the issued challenge."
        ) { group, payload, requester, view in
            try await group.decideMembership(payload, requester: requester, view: view, decision: .reject)
        }
    }

    /// A set under the moderators' contract, run by the group cell inside
    /// its gate. Refused to everyone else, refused for an unknown purpose,
    /// and refused while the group is stopped.
    private func registerMutation(
        owner: Identity,
        key: String,
        input: ValueType,
        returns: ValueType,
        description: String,
        _ body: @escaping @Sendable (GroupEntityCell, Object, Identity, GroupEntityCell.VaultView) async throws -> ValueType
    ) async {
        await registerExploreContract(
            requester: owner,
            key: key,
            method: .set,
            input: input,
            returns: returns,
            permissions: ["-w--"],
            description: .string(description)
        )
        await addInterceptForSet(requester: owner, key: key) { [weak self] _, payload, requester in
            guard let self else { return .null }
            let verdict = await self.admittedDecision("-w--", at: key, for: requester)
            guard verdict.allowed, let group = await self.groupCell() else {
                throw self.agreementRequired(verdict.decision)
            }
            let object: Object
            switch payload {
            case .object(let value): object = value
            case .null: object = [:]
            default: throw GroupEntityCellError.invalidPayload("payload_not_an_object")
            }
            do {
                return try await group.membershipCall(from: self, requester: requester, payload: object, mutation: true) { view in
                    try await body(group, object, requester, view)
                }
            } catch is GroupMembershipCallDenied {
                throw self.agreementRequired(verdict.decision)
            }
        }
    }

    static var admitInputSchema: ValueType {
        typealias Field = GroupEntityCell.ProposalField
        return ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.subject] = ExploreContract.schema(type: "object", description: "The new member's public descriptor.")
            $0[Field.recipient] = ExploreContract.schema(type: "string", description: "An identity id, instead of subject.")
            $0[Field.validUntil] = ExploreContract.schema(type: "string", description: "ISO 8601, or a date in the group's own pattern.")
            $0[GroupEntityCell.purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [Field.validUntil])
    }

    static var revokeInputSchema: ValueType {
        typealias Field = GroupEntityCell.ProposalField
        return ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.credentialIDs] = ExploreContract.schema(type: "list", description: "Ids of membership credentials the group issued.")
            $0[GroupEntityCell.purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [Field.credentialIDs])
    }
}
