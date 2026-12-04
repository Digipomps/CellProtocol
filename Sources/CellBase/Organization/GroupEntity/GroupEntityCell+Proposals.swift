// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Proposals, the owners' drafts, the single-use approval nonce and the
// decisions. The vault builds every proposal it will sign and decides again,
// on its own, whether a bundle may be signed.

extension GroupEntityCell {
    func setupProposalKeys(owner: Identity) async {
        await registerMutation(
            owner: owner,
            key: GroupEntityContract.proposalCreate,
            input: Self.createInputSchema,
            returns: Self.createResultSchema,
            description: "Has the vault build a proposal from its own state, with the requester as proposer. Nothing is signed."
        ) { cell, payload, requester, view in
            try await cell.createProposal(payload, requester: requester, view: view)
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.proposalChallenge,
            input: Self.challengeInputSchema,
            returns: Self.challengeResultSchema,
            description: "Issues the single-use nonce the requester's own approval or rejection of one proposal must answer. Valid for two minutes."
        ) { cell, payload, requester, view in
            try await cell.issueChallenge(payload, requester: requester, view: view)
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.proposalApprove,
            input: Self.decideInputSchema,
            returns: Self.decideResultSchema,
            description: "Records the requester's own approval, made with fresh authentication over the issued challenge. The vault signs when the policy's rule is met."
        ) { cell, payload, requester, view in
            try await cell.decide(payload, requester: requester, view: view, decision: .approve)
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.proposalReject,
            input: Self.decideInputSchema,
            returns: Self.decideResultSchema,
            description: "Records the requester's own rejection, made with fresh authentication over the issued challenge. A rejected proposal is over."
        ) { cell, payload, requester, view in
            try await cell.decide(payload, requester: requester, view: view, decision: .reject)
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.cataloguePropose,
            input: Self.catalogueInputSchema,
            returns: Self.createResultSchema,
            description: "Proposes a new role catalogue. The owners decide it under the governance rule; the vault signs nothing for it."
        ) { cell, payload, requester, view in
            try await cell.proposeCatalogue(payload, requester: requester, view: view)
        }
    }

    // MARK: proposal.create

    static var createInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.kind] = ExploreContract.schema(type: "string", description: "role.issue, role.revoke or policy.amend.")
            $0[ProposalField.subject] = ExploreContract.schema(type: "object", description: "role.issue: the recipient's public descriptor.")
            $0[ProposalField.recipient] = ExploreContract.schema(type: "string", description: "role.issue: an invitation code or identity id, instead of subject.")
            $0[ProposalField.role] = ExploreContract.schema(type: "string", description: "role.issue: a role of the group's catalogue.")
            $0[ProposalField.cohort] = ExploreContract.schema(type: "string", description: "role.issue, optional.")
            $0[ProposalField.validUntil] = ExploreContract.schema(type: "string", description: "role.issue: ISO 8601.")
            $0[ProposalField.credentialIDs] = ExploreContract.schema(type: "list", description: "role.revoke.")
            $0[ProposalField.templateID] = ExploreContract.schema(type: "string", description: "policy.amend: the ownership agreement template.")
            $0[ProposalField.addOwner] = ExploreContract.schema(type: "object", description: "policy.amend: the new owner's public descriptor.")
            $0[ProposalField.removeOwnerUUID] = ExploreContract.schema(type: "string", description: "policy.amend.")
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [ProposalField.kind])
    }

    static var createResultSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.proposalID] = ExploreContract.schema(type: "string")
            $0[ProposalField.proposalHash] = ExploreContract.schema(type: "string", description: "Base64. What the approval challenge is derived from.")
            $0[ProposalField.proposalJSON] = ExploreContract.schema(type: "data", description: "The proposal to approve, as JSON bytes.")
            $0[ProposalField.summary] = ExploreContract.schema(type: "string", description: "What will be signed or applied, in the group's language, with the fingerprint of the signed summary. The signed summary itself is in proposalJSON.")
            $0[ProposalField.summaryFingerprint] = ExploreContract.schema(type: "string", description: "The fingerprint of the signed, language-neutral summary.")
            $0[ProposalField.rule] = GroupEntitySchema.nullable("string", description: "The id of the rule of the policy in force that decides the action: the amendment rule for policy.amend, otherwise the first rule covering it. An id, never shown.")
            $0[ProposalField.expiresAt] = ExploreContract.schema(type: "string", description: "ISO 8601.")
        }, requiredKeys: [ProposalField.proposalID, ProposalField.proposalHash, ProposalField.proposalJSON, ProposalField.summary, ProposalField.expiresAt])
    }

    static func text(_ payload: Object, _ field: String) throws -> String {
        guard case .string(let raw)? = payload[field] else {
            throw GroupEntityCellError.invalidPayload("\(field)_missing")
        }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else {
            throw GroupEntityCellError.invalidPayload("\(field)_missing")
        }
        return trimmed
    }

    /// A public descriptor from a payload: JSON bytes, or an object in the
    /// form the definition file takes.
    static func descriptor(_ payload: Object, _ field: String) throws -> IdentityPublicKeyDescriptor {
        let json: Data
        switch payload[field] {
        case .data(let data)?:
            json = data
        case .object(let object)?:
            var plain: [String: String] = [:]
            for (key, value) in object {
                guard case .string(let text) = value else {
                    throw GroupEntityCellError.invalidPayload("\(field)_undecodable")
                }
                plain[key] = text
            }
            guard let data = try? JSONSerialization.data(withJSONObject: plain) else {
                throw GroupEntityCellError.invalidPayload("\(field)_undecodable")
            }
            json = data
        default:
            throw GroupEntityCellError.invalidPayload("\(field)_missing")
        }
        guard let descriptor = try? JSONDecoder().decode(IdentityPublicKeyDescriptor.self, from: json) else {
            throw GroupEntityCellError.invalidPayload("\(field)_undecodable")
        }
        return descriptor
    }

    /// Who a role is for: a full descriptor, or a reference the host's
    /// recipient directory turns into one.
    static func roleSubject(_ payload: Object, requester: Identity, bound: Bound) async throws -> IdentityPublicKeyDescriptor {
        if payload[ProposalField.subject] != nil {
            return try descriptor(payload, ProposalField.subject)
        }
        guard payload[ProposalField.recipient] != nil else {
            throw GroupEntityCellError.invalidPayload("\(ProposalField.subject)_missing")
        }
        let reference = try text(payload, ProposalField.recipient)
        let recipients = bound.adapters.recipients
        guard recipients.isAvailable else {
            throw GroupEntityCellError.refused(NoRecipientDirectory.refusalCode)
        }
        guard let resolved = await recipients.resolve(reference: reference, requester: requester) else {
            throw GroupEntityCellError.refused("recipient_unknown")
        }
        return resolved.descriptor
    }

    /// The next policy version, built from the one in force: same id, the
    /// next version number, the hash of the one it replaces, the new owner
    /// list and the chosen template. One owner is one key: two owners with
    /// the same uuid or the same key bytes are refused.
    static func nextPolicy(_ payload: Object, ledger: Ledger, bound: Bound) throws -> GovernancePolicy {
        let current = ledger.policy
        var owners = current.owners
        var templateID = Self.templateID(of: current)
        var changed = false

        switch payload[ProposalField.templateID] {
        case nil, .null?:
            break
        default:
            let wanted = try text(payload, ProposalField.templateID)
            guard OwnershipAgreement.templates.contains(where: { $0.templateID == wanted }) else {
                throw GroupEntityCellError.invalidPayload("templateID_unknown")
            }
            if wanted != templateID {
                templateID = wanted
                changed = true
            }
        }
        switch payload[ProposalField.addOwner] {
        case nil, .null?:
            break
        default:
            let added = try descriptor(payload, ProposalField.addOwner)
            guard owners.contains(where: { $0.uuid == added.uuid }) == false else {
                throw GroupEntityCellError.refused("duplicate_owner")
            }
            guard owners.contains(where: { $0.publicKey == added.publicKey }) == false else {
                throw GroupEntityCellError.refused("duplicate_owner_key")
            }
            // The group's own identities are held by the node, not by a
            // person: neither can become an owner.
            for own in [bound.definition.custodianKey, bound.definition.cellOwnerKey] {
                guard added.uuid != own.uuid, added.publicKey != own.publicKey else {
                    throw GroupEntityCellError.refused("owner_is_group_identity")
                }
            }
            owners.append(added)
            changed = true
        }
        switch payload[ProposalField.removeOwnerUUID] {
        case nil, .null?:
            break
        default:
            let removed = try text(payload, ProposalField.removeOwnerUUID)
            guard owners.contains(where: { $0.uuid == removed }) else {
                throw GroupEntityCellError.refused("owner_unknown")
            }
            owners.removeAll { $0.uuid == removed }
            changed = true
        }
        guard changed else {
            throw GroupEntityCellError.refused("nothing_to_amend")
        }
        // Owners past the cap would compete for draft places with no way to
        // free them (G7): a policy with more is refused, and no owner is
        // dropped to make room.
        guard owners.count <= Self.maximumOwners else {
            throw GroupEntityCellError.refused("too_many_owners")
        }
        guard Set(owners.map(\.publicKey)).count == owners.count else {
            throw GroupEntityCellError.refused("duplicate_owner_key")
        }
        guard let agreement = OwnershipAgreement.templates.first(where: { $0.templateID == templateID }) else {
            throw GroupEntityCellError.refused("template_unknown")
        }
        return try nextPolicy(
            replacing: current, hash: ledger.policyHash, owners: owners, agreement: agreement,
            validFrom: IdentityLinkProtocolService.iso8601(bound.context.now))
    }

    /// The next version of `current` with `owners` and `agreement`: same id,
    /// the next version number, `hash` as the one it replaces. Everything
    /// else the owners did not change carries over: the owner role, every
    /// member's start date, other evidence, and, in a group that admits
    /// members, its moderators, its membership rule and its member role.
    static func nextPolicy(
        replacing current: GovernancePolicy,
        hash: Data,
        owners: [IdentityPublicKeyDescriptor],
        agreement: OwnershipAgreement,
        validFrom: String
    ) throws -> GovernancePolicy {
        var since: [String: String] = [:]
        for member in current.members {
            since[member.identity.uuid] = member.validFrom
        }
        // A group that admits members keeps doing so: its moderators, its
        // membership rule and its member role carry over to the next
        // version. Only an amendment that says so may change them.
        var moderatorRoleID: OrganizationRole?
        if current.coversMembership {
            let roles = current.moderatorRoleIDs
            guard roles.count == 1, current.memberRoleID != nil else {
                throw GroupEntityCellError.refused("membership_roles_unknown")
            }
            moderatorRoleID = roles[0]
        }
        do {
            return try GovernancePolicy.ownerGroup(
                policyID: current.policyID,
                version: current.version + 1,
                previousPolicyHash: hash,
                owners: owners,
                agreement: agreement,
                ownerRoleID: current.ownerRoleID,
                moderatorRoleID: moderatorRoleID,
                memberRoleID: moderatorRoleID == nil ? nil : current.memberRoleID,
                evidence: current.evidence.filter { $0.kind != OwnershipAgreement.evidenceKind },
                validFrom: validFrom,
                ownerValidFrom: since,
                moderators: current.moderators,
                admitsMembers: moderatorRoleID != nil
            )
        } catch OwnershipAgreementError.noOwners {
            throw GroupEntityCellError.refused("no_owners")
        } catch OwnershipAgreementError.duplicateOwner {
            throw GroupEntityCellError.refused("duplicate_owner")
        } catch OwnershipAgreementError.quorumCannotBeMet {
            throw GroupEntityCellError.refused("quorum_cannot_be_met")
        } catch OwnershipAgreementError.duplicateModerator,
                OwnershipAgreementError.membershipRolesMissing,
                OwnershipAgreementError.moderatorRoleIsOwnerRole {
            throw GroupEntityCellError.refused("membership_roles_unknown")
        } catch OwnershipAgreementError.invalidPolicy(let reason) {
            throw GroupEntityCellError.refused(reason.reasonCode)
        }
    }

    /// The ledger of a group that is ready, with its binding.
    func ready(_ view: VaultView) throws -> (ledger: Ledger, bound: Bound) {
        let phase = self.phase(view)
        guard phase == .ready, let ledger = view.ledger, let bound = view.bound else {
            throw Self.notReady(phase)
        }
        return (ledger, bound)
    }

    /// The requester as the group holds it: the stored descriptor of the
    /// member with the requester's key who holds a role a rule deciding
    /// `actionClass` requires, in the policy in force. Its label may differ
    /// from the one the requester's identity carries now. Who may propose
    /// or decide follows the rules, never a role's name; the vault decides
    /// again on its own.
    /// Purpose access-in-agreement (iteration 6).
    func storedMember(
        _ requester: Identity, actingOn actionClass: String, view: VaultView
    ) throws -> IdentityPublicKeyDescriptor {
        guard let presented = Self.presented(requester),
              phase(view) == .ready, let ledger = view.ledger,
              let member = ledger.policy.member(presented, actingOn: actionClass) else {
            throw GroupEntityCellError.refused("requester_unknown")
        }
        return member.identity
    }

    /// The action classes `proposal.create` takes.
    static let ownerProposalKinds: Set<String> = [
        OrganizationActionClass.roleIssue, OrganizationActionClass.roleRevoke, OrganizationActionClass.policyAmend,
    ]

    /// The first part of a request to the vault's `propose`: the kind, and
    /// the proposer as the group holds them. Refused when the requester may
    /// not act on `kind`, and when too many proposals wait.
    func proposalRequest(
        kind: String, requester: Identity, view: VaultView
    ) throws -> (request: Object, proposer: IdentityPublicKeyDescriptor) {
        let proposer = try storedMember(requester, actingOn: kind, view: view)
        guard let proposerJSON = try? Self.jsonData(proposer) else {
            throw GroupEntityCellError.refused("requester_unknown")
        }
        guard read({ $0.log.records }).filter({ $0.status == .pending }).count < Self.maximumPendingProposals else {
            throw GroupEntityCellError.refused("too_many_pending")
        }
        typealias Action = OrganizationVaultCell.ActionField
        let request = GroupEntitySchema.object {
            $0[Action.kind] = .string(kind)
            $0[Action.proposer] = .data(proposerJSON)
        }
        return (request, proposer)
    }

    /// Asks the vault to build the proposal, with the requester as proposer,
    /// and keeps it as waiting. The summary is the vault's own.
    func createProposal(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        let (ledger, bound) = try ready(view)
        typealias Action = OrganizationVaultCell.ActionField
        let kind = try Self.text(payload, ProposalField.kind)
        guard Self.ownerProposalKinds.contains(kind) else {
            throw GroupEntityCellError.invalidPayload("kind_unsupported")
        }
        let started = try proposalRequest(kind: kind, requester: requester, view: view)
        var request = started.request
        let proposer = started.proposer
        var recipient: IdentityPublicKeyDescriptor?
        switch kind {
        case OrganizationActionClass.roleIssue:
            let role = try Self.text(payload, ProposalField.role)
            // The catalogue guards against a role typed wrong. It is checked
            // before anyone is looked up.
            guard currentCatalogue(bound).allows(role) else {
                throw GroupEntityCellError.invalidPayload("role_unknown")
            }
            let subject = try await Self.roleSubject(payload, requester: requester, bound: bound)
            recipient = subject
            request[Action.subject] = .data(try Self.jsonData(subject))
            request[Action.role] = .string(role)
            request[Action.validUntil] = .string(try Self.text(payload, ProposalField.validUntil))
            if let cohort = payload[ProposalField.cohort] {
                request[Action.cohort] = cohort
            }
        case OrganizationActionClass.roleRevoke:
            guard case .list? = payload[ProposalField.credentialIDs] else {
                throw GroupEntityCellError.invalidPayload("\(ProposalField.credentialIDs)_missing")
            }
            request[Action.credentialIDs] = payload[ProposalField.credentialIDs]
        case OrganizationActionClass.policyAmend:
            let next = try Self.nextPolicy(payload, ledger: ledger, bound: bound)
            request[Action.policyJSON] = .data(try Self.jsonData(next))
        default:
            throw GroupEntityCellError.invalidPayload("kind_unsupported")
        }
        return try await proposeThroughVault(
            request, proposer: proposer, recipient: recipient, requester: requester, ledger: ledger, bound: bound)
    }

    /// Has the vault build the proposal `request` asks for, checks it is the
    /// one asked for, and keeps it as waiting.
    func proposeThroughVault(
        _ request: Object,
        proposer: IdentityPublicKeyDescriptor,
        recipient: IdentityPublicKeyDescriptor?,
        requester: Identity,
        ledger: Ledger,
        bound: Bound
    ) async throws -> ValueType {
        typealias Action = OrganizationVaultCell.ActionField
        let answer: ValueType?
        do {
            let (vault, owner) = try await vault(bound)
            answer = try await vault.set(
                keypath: OrganizationVaultCellContract.propose,
                value: .object(request),
                requester: owner
            )
        } catch {
            throw Self.mapped(error)
        }
        guard case .object(let built)? = answer,
              case .data(let proposalJSON)? = built[Action.proposalJSON],
              case .data(let payloadJSON)? = built[Action.payloadJSON],
              let proposal = try? JSONDecoder().decode(OrganizationActionProposal.self, from: proposalJSON),
              proposal.proposer == proposer,
              case .string(let kind)? = request[Action.kind], proposal.actionClass == kind,
              proposal.organizationAnchorID == bound.definition.anchor.id else {
            throw GroupEntityCellError.notReady(.vaultUnreachable)
        }
        return try await record(
            proposal, payloadJSON: payloadJSON, recipient: recipient, requester: requester, ledger: ledger, bound: bound)
    }

    /// Keeps a proposal as waiting, stored, and answers what an owner needs
    /// to decide on it.
    func record(
        _ proposal: OrganizationActionProposal,
        payloadJSON: Data,
        recipient: IdentityPublicKeyDescriptor? = nil,
        requester: Identity,
        ledger: Ledger,
        bound: Bound
    ) async throws -> ValueType {
        guard let proposalHash = try? proposal.proposalHash(),
              let proposalJSON = try? Self.jsonData(proposal) else {
            throw GroupEntityCellError.notReady(.vaultUnreachable)
        }
        var next = read { $0.log }
        next.records.append(GroupProposalRecord(proposal: proposal, payloadJSON: payloadJSON, recipient: recipient))
        do {
            try next.append(
                GroupProposalEventKind.created,
                proposalID: proposal.proposalID,
                actorUUID: requester.uuid,
                detail: proposal.actionClass,
                now: bound.context.now
            )
        } catch {
            throw GroupEntityCellError.notReady(.logUndecodable)
        }
        try await persistLog(next)
        emit(Self.proposalCreatedTopic, [ProposalField.proposalID: .string(proposal.proposalID)])
        // The rule that decides: the amendment rule for `policy.amend`,
        // otherwise the first rule the evaluator tries.
        let rule = proposal.actionClass == OrganizationActionClass.policyAmend
            ? ledger.policy.amendmentRuleID
            : Self.rules(for: proposal.actionClass, in: ledger.policy).first?.ruleID
        let summary = summaryText(proposal.payloadSummary, payloadJSON: payloadJSON, proposal: proposal,
                                  ledger: ledger, bound: bound, own: recipient)
        return .object(GroupEntitySchema.object {
            $0[ProposalField.proposalID] = .string(proposal.proposalID)
            $0[ProposalField.proposalHash] = .string(proposalHash.base64EncodedString())
            $0[ProposalField.proposalJSON] = .data(proposalJSON)
            $0[ProposalField.summary] = .string(summary.display)
            $0[ProposalField.summaryFingerprint] = .string(summary.fingerprint)
            $0[ProposalField.rule] = rule.map(ValueType.string) ?? .null
            $0[ProposalField.expiresAt] = .string(proposal.expiresAt)
        })
    }

    // MARK: Wrapper keys and drafts

    static var draftValueSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[DraftField.value] = ExploreContract.schema(type: "string", description: "The text. A bare string is taken the same way.")
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [DraftField.value])
    }

    static var draftIDSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[DraftField.id] = ExploreContract.schema(type: "string", description: "The id of the chosen row. A bare string is taken the same way.")
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [DraftField.id])
    }

    static var emptyInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [])
    }

    static var newRoleSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[DraftField.recipient] = ExploreContract.schema(type: "string")
            $0[DraftField.recipientResolved] = ExploreContract.schema(type: "string")
            $0[DraftField.roles] = ExploreContract.schema(type: "list")
            $0[DraftField.selectedRole] = GroupEntitySchema.nullable("string", description: "A role id, or null.")
            $0[DraftField.cohorts] = ExploreContract.schema(type: "list")
            $0[DraftField.selectedCohort] = GroupEntitySchema.nullable("string", description: "A cohort, or null.")
            $0[DraftField.validUntil] = ExploreContract.schema(type: "string", description: "As typed: the group's date pattern or ISO 8601.")
            $0[DraftField.preview] = ExploreContract.schema(type: "string")
            $0[DraftField.previewCode] = GroupEntitySchema.nullable("string")
            $0[DraftField.previewFingerprint] = GroupEntitySchema.nullable(
                "string", description: "The fingerprint of the summary the vault will make for this role, or null.")
            $0[DraftField.rule] = ExploreContract.schema(type: "string")
            $0[DraftField.ruleCode] = GroupEntitySchema.nullable("string")
        }, requiredKeys: [DraftField.recipient, DraftField.roles, DraftField.cohorts, DraftField.validUntil])
    }

    /// The keys the approved surfaces call. Each is a thin wrapper: a draft
    /// key changes the requester's own draft, and a proposing key builds the
    /// payload and goes through `createProposal` like `proposal.create`.
    func setupWrapperKeys(owner: Identity) async {
        await registerMutation(
            owner: owner,
            key: GroupEntityContract.ownerPropose,
            input: ExploreContract.objectSchema(properties: GroupEntitySchema.object {
                $0[ProposalField.subject] = ExploreContract.schema(type: "object", description: "The new owner's public descriptor.")
                $0[ProposalField.recipient] = ExploreContract.schema(type: "string", description: "An invitation code or identity id, instead of subject.")
                $0[Self.purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
            }, requiredKeys: []),
            returns: Self.createResultSchema,
            description: "Proposes the next policy version with one more owner. Nothing is signed."
        ) { cell, payload, requester, view in
            let (_, bound) = try cell.ready(view)
            let added = try Self.jsonData(try await Self.roleSubject(payload, requester: requester, bound: bound))
            return try await cell.createProposal(GroupEntitySchema.object {
                $0[ProposalField.kind] = .string(OrganizationActionClass.policyAmend)
                $0[ProposalField.addOwner] = .data(added)
            }, requester: requester, view: view)
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.agreementTemplateSet,
            input: Self.draftIDSchema,
            returns: ExploreContract.objectSchema(
                properties: [StateField.selectedTemplate: ExploreContract.schema(type: "string")],
                requiredKeys: [StateField.selectedTemplate]
            ),
            description: "Chooses an ownership agreement template in the requester's own draft. Nothing is proposed.",
            bareValueField: DraftField.id
        ) { cell, payload, requester, view in
            let (ledger, _) = try cell.ready(view)
            let wanted = try Self.text(payload, DraftField.id)
            guard OwnershipAgreement.templates.contains(where: { $0.templateID == wanted }) else {
                throw GroupEntityCellError.invalidPayload("templateID_unknown")
            }
            // Choosing the template in force is choosing nothing.
            let inForce = Self.templateID(of: ledger.policy)
            try cell.updateDraft(of: requester) { $0.selectedTemplate = wanted == inForce ? nil : wanted }
            return .object([StateField.selectedTemplate: .string(wanted)])
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.agreementPropose,
            input: Self.emptyInputSchema,
            returns: Self.createResultSchema,
            description: "Proposes the next policy version with the template the requester has chosen. Nothing is signed."
        ) { cell, _, requester, view in
            _ = try cell.ready(view)
            guard let wanted = cell.draft(of: requester).selectedTemplate else {
                throw GroupEntityCellError.refused("nothing_to_amend")
            }
            let created = try await cell.createProposal(GroupEntitySchema.object {
                $0[ProposalField.kind] = .string(OrganizationActionClass.policyAmend)
                $0[ProposalField.templateID] = .string(wanted)
            }, requester: requester, view: view)
            try cell.updateDraft(of: requester) { $0.selectedTemplate = nil }
            return created
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.roleRevoke,
            input: Self.draftIDSchema,
            returns: Self.createResultSchema,
            description: "Proposes to revoke the role in one row of state.roles. Nothing is signed.",
            bareValueField: DraftField.id
        ) { cell, payload, requester, view in
            _ = try cell.ready(view)
            let credentialID = try Self.text(payload, DraftField.id)
            return try await cell.createProposal(GroupEntitySchema.object {
                $0[ProposalField.kind] = .string(OrganizationActionClass.roleRevoke)
                $0[ProposalField.credentialIDs] = .list([.string(credentialID)])
            }, requester: requester, view: view)
        }

        for key in [GroupEntityContract.roleNew, GroupEntityContract.newRoleCancel] {
            await registerMutation(
                owner: owner,
                key: key,
                input: Self.emptyInputSchema,
                returns: Self.newRoleSchema,
                description: key == GroupEntityContract.roleNew
                    ? "Starts the requester's own draft for a new role from empty."
                    : "Clears the requester's own draft for a new role."
            ) { cell, _, requester, view in
                let (ledger, bound) = try cell.ready(view)
                try cell.updateDraft(of: requester) { $0.newRole = NewRoleDraft() }
                return cell.newRoleValue(NewRoleDraft(), ledger: ledger, bound: bound)
            }
        }

        await registerDraftField(
            owner: owner,
            key: GroupEntityContract.newRoleRecipientSet,
            input: Self.draftValueSchema,
            bareValueField: DraftField.value,
            description: "Sets who the new role is for in the requester's own draft: an invitation code or identity id."
        ) { _, text, requester, bound, draft in
            draft.recipient = text
            let resolved = await Self.resolvedRecipient(text, requester: requester, bound: bound)
            draft.recipientResolved = resolved.text
            draft.recipientLabel = resolved.label
            draft.recipientDID = resolved.did
        }
        await registerDraftField(
            owner: owner,
            key: GroupEntityContract.newRoleValidUntilSet,
            input: Self.draftValueSchema,
            bareValueField: DraftField.value,
            description: "Sets how long the new role is valid in the requester's own draft: the group's date pattern or ISO 8601."
        ) { _, text, _, bound, draft in
            guard text.isEmpty || Self.validUntilISO(text, bound: bound) != nil else {
                throw GroupEntityCellError.invalidPayload("validUntil_invalid")
            }
            draft.validUntil = text
        }
        await registerDraftField(
            owner: owner,
            key: GroupEntityContract.newRoleRoleSet,
            input: Self.draftIDSchema,
            bareValueField: DraftField.id,
            description: "Chooses the role in the requester's own draft. It must be in the group's role catalogue."
        ) { cell, text, _, bound, draft in
            guard text.isEmpty || cell.currentCatalogue(bound).allows(text) else {
                throw GroupEntityCellError.invalidPayload("role_unknown")
            }
            draft.role = text.isEmpty ? nil : text
        }
        await registerDraftField(
            owner: owner,
            key: GroupEntityContract.newRoleCohortSet,
            input: Self.draftIDSchema,
            bareValueField: DraftField.id,
            description: "Chooses the cohort in the requester's own draft."
        ) { _, text, _, _, draft in
            draft.cohort = text.isEmpty ? nil : text
        }

        await registerMutation(
            owner: owner,
            key: GroupEntityContract.newRoleSubmit,
            input: Self.emptyInputSchema,
            returns: Self.createResultSchema,
            description: "Proposes the role in the requester's own draft. Nothing is signed until an owner approves."
        ) { cell, _, requester, view in
            let (_, bound) = try cell.ready(view)
            let draft = cell.draft(of: requester).newRole
            guard draft.recipient.isEmpty == false else {
                throw GroupEntityCellError.invalidPayload("\(ProposalField.recipient)_missing")
            }
            guard let role = draft.role else {
                throw GroupEntityCellError.invalidPayload("\(ProposalField.role)_missing")
            }
            guard draft.validUntil.isEmpty == false else {
                throw GroupEntityCellError.invalidPayload("\(ProposalField.validUntil)_missing")
            }
            guard let validUntil = Self.validUntilISO(draft.validUntil, bound: bound) else {
                throw GroupEntityCellError.invalidPayload("\(ProposalField.validUntil)_invalid")
            }
            let created = try await cell.createProposal(GroupEntitySchema.object {
                $0[ProposalField.kind] = .string(OrganizationActionClass.roleIssue)
                $0[ProposalField.recipient] = .string(draft.recipient)
                $0[ProposalField.role] = .string(role)
                $0[ProposalField.validUntil] = .string(validUntil)
                if let cohort = draft.cohort {
                    $0[ProposalField.cohort] = .string(cohort)
                }
            }, requester: requester, view: view)
            try cell.updateDraft(of: requester) { $0.newRole = NewRoleDraft() }
            return created
        }
    }

    /// One field of the requester's own draft for a new role. Answers the
    /// draft as `state.newRole` shows it.
    func registerDraftField(
        owner: Identity,
        key: String,
        input: ValueType,
        bareValueField: String,
        description: String,
        _ change: @escaping @Sendable (GroupEntityCell, String, Identity, Bound, inout NewRoleDraft) async throws -> Void
    ) async {
        await registerMutation(
            owner: owner,
            key: key,
            input: input,
            returns: Self.newRoleSchema,
            description: description,
            bareValueField: bareValueField
        ) { cell, payload, requester, view in
            let (ledger, bound) = try cell.ready(view)
            guard case .string(let raw)? = payload[bareValueField] else {
                throw GroupEntityCellError.invalidPayload("\(bareValueField)_missing")
            }
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard text.count <= Self.maximumDraftFieldLength else {
                throw GroupEntityCellError.invalidPayload("\(bareValueField)_too_long")
            }
            var next = cell.draft(of: requester).newRole
            try await change(cell, text, requester, bound, &next)
            let changed = next
            try cell.updateDraft(of: requester) { $0.newRole = changed }
            return cell.newRoleValue(changed, ledger: ledger, bound: bound)
        }
    }

    /// What the owner is told about the reference they typed, and, when
    /// the host's resolver found the recipient, their name and their key's
    /// DID. Whether they accepted the invitation is said only when the
    /// resolver knows.
    ///
    /// The name is the display name of the descriptor the resolver found,
    /// the one the proposal keeps and its summary is named from; the
    /// resolver's own label is not a name (a host may put a placeholder of
    /// its own there). A recipient without one is said by their identity
    /// suffix alone, in the group's words. The suffix is the one the
    /// approver is shown: the last four characters of the key's did:key.
    static func resolvedRecipient(
        _ reference: String, requester: Identity, bound: Bound
    ) async -> (text: String, label: String, did: String?) {
        let recipients = bound.adapters.recipients
        guard reference.isEmpty == false, recipients.isAvailable else {
            return ("", "", nil)
        }
        guard let resolved = await recipients.resolve(reference: reference, requester: requester) else {
            return (bound.messages.sentence(.recipientNotFound), "", nil)
        }
        let accepted = await recipients.invitationAccepted(reference: reference, requester: requester) == true
        let name = resolved.descriptor.displayName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let suffix = GroupLabels.identitySuffix(of: resolved.descriptor)
        let text: String
        if name.isEmpty {
            text = bound.messages.sentence(
                accepted ? .recipientResolvedUnnamedAccepted : .recipientResolvedUnnamed, ["suffix": suffix])
        } else {
            text = bound.messages.sentence(
                accepted ? .recipientResolvedAccepted : .recipientResolved, ["label": name, "suffix": suffix])
        }
        return (text, name, GroupLabels.did(of: resolved.descriptor))
    }

    /// "Valid until" as the vault takes it. ISO 8601 is passed on as typed;
    /// a date in the group's own pattern means to the end of that day in the
    /// group's time zone.
    static func validUntilISO(_ text: String, bound: Bound) -> String? {
        validUntilISO(text, definition: bound.definition)
    }

    /// "Valid until" as the vault takes it, for the group `definition`
    /// declares: its date pattern, the one its surface shows as the hint
    /// unless it words the hint itself, and its time zone.
    static func validUntilISO(_ text: String, definition: GroupDefinition) -> String? {
        if GroupDefinition.date(text) != nil {
            return text
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let zone = TimeZone(identifier: definition.timeZoneID) ?? TimeZone(secondsFromGMT: 0)
        formatter.timeZone = zone
        formatter.dateFormat = definition.messages.pattern(for: .dateFormat)
        formatter.isLenient = false
        // A date that does not exist (31.02) is not moved to one that does:
        // it must print back as typed.
        guard let day = formatter.date(from: text), formatter.string(from: day) == text else {
            return nil
        }
        var calendar = Calendar(identifier: .gregorian)
        if let zone {
            calendar.timeZone = zone
        }
        var parts = calendar.dateComponents([.year, .month, .day], from: day)
        parts.hour = 23
        parts.minute = 59
        parts.second = 59
        guard let end = calendar.date(from: parts) else { return nil }
        return IdentityLinkProtocolService.iso8601(end)
    }

    /// The requester's draft as the surface reads it, with the choices a
    /// picker offers and what the group would say with the draft as it is.
    func newRoleValue(_ draft: NewRoleDraft, ledger: Ledger, bound: Bound) -> ValueType {
        let messages = bound.messages
        let labels = GroupLabels.shipped
        let locale = bound.definition.displayLocale
        let catalogue = currentCatalogue(bound)
        // A role is shown by its label: from the catalogue, or a placeholder
        // with a fingerprint of the id. Never by the id.
        func label(_ roleID: String) -> String {
            labels.roleName(roleID, catalogue: catalogue, policy: ledger.policy, locale: locale).text
        }
        var roles = ValueTypeList()
        switch catalogue {
        case .closed(let list):
            for role in list {
                roles.append(.object(["id": .string(role.id), "label": .string(label(role.id))]))
            }
        case .open:
            // Any role may be given. The picker offers the ones the group
            // has given, and the one drafted.
            var known = Set<String>()
            for credential in ledger.credentials {
                if case .string(let role)? = credential.credentialSubject[OrganizationRoleCredential.Field.role] {
                    known.insert(role)
                }
            }
            if let role = draft.role {
                known.insert(role)
            }
            for role in known.sorted() {
                roles.append(.object(["id": .string(role), "label": .string(label(role))]))
            }
        }
        // The cohorts the group has given roles in, and the one drafted.
        var known = Set<String>()
        for credential in ledger.credentials {
            if case .string(let cohort)? = credential.credentialSubject[OrganizationRoleCredential.Field.cohort] {
                known.insert(cohort)
            }
        }
        if let cohort = draft.cohort {
            known.insert(cohort)
        }
        var cohorts = ValueTypeList()
        for cohort in known.sorted() {
            cohorts.append(.object(["id": .string(cohort), "label": .string(cohort)]))
        }

        var preview = ""
        var previewCode: GroupMessageCode?
        var previewFingerprint: String?
        if draft.recipient.isEmpty == false, let role = draft.role, let until = Self.validUntilISO(draft.validUntil, bound: bound) {
            // The recipient by name when the resolver found them and their
            // descriptor has one, the line above the preview saying which
            // identity that is; one without a name by their identity suffix;
            // one the resolver did not find as the owner typed them.
            let who: String
            if draft.recipientLabel.isEmpty == false {
                who = draft.recipientLabel
            } else if let did = draft.recipientDID {
                who = Self.shortIdentity(did, messages)
            } else {
                who = draft.recipient
            }
            var values = [
                "group": bound.definition.displayName,
                "who": who,
                "role": label(role),
                "date": Self.formatted(until, .dateFormat, bound),
            ]
            if let cohort = draft.cohort {
                values["cohort"] = cohort
                previewCode = .newRolePreviewCohort
            } else {
                previewCode = .newRolePreview
            }
            preview = messages.sentence(previewCode ?? .newRolePreview, values)
            // The summary the vault will make for this role is known before
            // it is proposed: it is built from the credential's fields alone.
            // Its fingerprint is the one the approver is shown.
            if let did = draft.recipientDID {
                let summary = OrganizationRoleCredential.summary(
                    holder: did, role: role, validUntil: until, cohort: draft.cohort, admittedVia: nil,
                    displayName: bound.definition.displayName)
                let fingerprint = GroupLabels.fingerprint(summary)
                var gaps: [GroupLabelGap] = []
                preview += " " + labels.sentence("summary.reference", ["fingerprint": fingerprint], locale: locale, gaps: &gaps)
                previewFingerprint = fingerprint
            }
        }
        var rule = ""
        var ruleCode: GroupMessageCode?
        let roleIssue = OrganizationActionClass.roleIssue
        if Self.rules(for: roleIssue, in: ledger.policy).isEmpty == false {
            let requires = Self.requirementText(for: roleIssue, in: ledger.policy, messages)
            rule = messages.sentence(.newRoleRule, [
                "rule": labels.actionName(roleIssue, locale: locale).text, "requires": requires.text,
            ])
            ruleCode = .newRoleRule
        }
        return .object(GroupEntitySchema.object {
            $0[DraftField.recipient] = .string(draft.recipient)
            $0[DraftField.recipientResolved] = .string(draft.recipientResolved)
            $0[DraftField.roles] = .list(roles)
            $0[DraftField.selectedRole] = draft.role.map(ValueType.string) ?? .null
            $0[DraftField.cohorts] = .list(cohorts)
            $0[DraftField.selectedCohort] = draft.cohort.map(ValueType.string) ?? .null
            $0[DraftField.validUntil] = .string(draft.validUntil)
            $0[DraftField.preview] = .string(preview)
            $0[DraftField.previewCode] = previewCode.map { .string($0.rawValue) } ?? .null
            $0[DraftField.previewFingerprint] = previewFingerprint.map(ValueType.string) ?? .null
            $0[DraftField.rule] = .string(rule)
            $0[DraftField.ruleCode] = ruleCode.map { .string($0.rawValue) } ?? .null
        })
    }

    // MARK: proposal.challenge

    static var challengeInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.proposalID] = ExploreContract.schema(type: "string")
            $0[ProposalField.decision] = ExploreContract.schema(type: "string", description: "approve or reject.")
            $0[ProposalField.locale] = ExploreContract.schema(type: "string", description: "Optional. The approver's language tag; the shown summary is in it. Default: the group's language.")
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [ProposalField.proposalID, ProposalField.decision])
    }

    static var challengeResultSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.proposalID] = ExploreContract.schema(type: "string")
            $0[ProposalField.proposalHash] = ExploreContract.schema(type: "string", description: "Base64.")
            $0[ProposalField.decision] = ExploreContract.schema(type: "string")
            $0[ProposalField.nonce] = ExploreContract.schema(type: "data", description: "Single use.")
            $0[ProposalField.challenge] = ExploreContract.schema(type: "data", description: "What the fresh authentication must answer.")
            $0[ProposalField.expiresAt] = ExploreContract.schema(type: "string", description: "ISO 8601. At most two minutes ahead.")
            $0[ProposalField.approverJSON] = ExploreContract.schema(type: "data", description: "The requester's descriptor as the group holds it. The approval names this approver.")
            $0[ProposalField.shownSummary] = ExploreContract.schema(type: "object", description: "The proposal's signed summary as this group shows it, in the requested language, named with everything the group names it with (the policy in force and the proposed one, the catalogue in force and the proposed one, the credentials): locale, code, text, display, fingerprint, gaps.")
        }, requiredKeys: [
            ProposalField.proposalID, ProposalField.proposalHash, ProposalField.decision, ProposalField.nonce,
            ProposalField.challenge, ProposalField.expiresAt, ProposalField.approverJSON,
        ])
    }

    /// Issues the nonce for one answer: this proposal, this decision, this
    /// approver. A second call replaces the first nonce.
    func issueChallenge(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        let (ledger, bound) = try ready(view)
        let proposalID = try Self.text(payload, ProposalField.proposalID)
        guard let decision = OrganizationApprovalDecision(rawValue: try Self.text(payload, ProposalField.decision)) else {
            throw GroupEntityCellError.invalidPayload("decision_unknown")
        }
        var locale = bound.definition.displayLocale
        if let value = payload[ProposalField.locale], value != .null {
            guard case .string(let tag) = value, GroupLabelLocale.isValid(tag) else {
                throw GroupEntityCellError.invalidPayload("locale_invalid")
            }
            locale = tag
        }
        guard let record = read({ $0.log.records }).first(where: { $0.proposal.proposalID == proposalID }) else {
            throw GroupEntityCellError.refused("proposal_unknown")
        }
        guard record.status == .pending else {
            throw GroupEntityCellError.refused(record.status == .expired ? "proposal_expired" : "proposal_not_pending")
        }
        let approver = try storedMember(requester, actingOn: record.proposal.actionClass, view: view)
        guard record.approvals.contains(where: { $0.approver.uuid == approver.uuid }) == false else {
            throw GroupEntityCellError.refused("already_decided")
        }
        guard let proposalHash = try? record.proposal.proposalHash(),
              let approverJSON = try? Self.jsonData(approver) else {
            throw GroupEntityCellError.notReady(.logUndecodable)
        }
        let issued: GroupApprovalNonce
        do {
            issued = try write {
                try $0.nonces.issue(
                    proposalHash: proposalHash, decision: decision, approverUUID: approver.uuid,
                    now: bound.context.now)
            }
        } catch let refusal as GroupApprovalNonceRefusal {
            throw GroupEntityCellError.refused(refusal.rawValue)
        }
        // What the approver reads before answering: the group's own
        // rendering, with the same context as its state and log use.
        let shown = summaryText(record.proposal.payloadSummary, payloadJSON: record.payloadJSON,
                                proposal: record.proposal, ledger: ledger, bound: bound, locale: locale,
                                own: record.recipient)
        return .object(GroupEntitySchema.object {
            $0[ProposalField.proposalID] = .string(proposalID)
            $0[ProposalField.proposalHash] = .string(proposalHash.base64EncodedString())
            $0[ProposalField.decision] = .string(decision.rawValue)
            $0[ProposalField.nonce] = .data(issued.nonce)
            $0[ProposalField.challenge] = .data(issued.challenge)
            $0[ProposalField.expiresAt] = .string(IdentityLinkProtocolService.iso8601(issued.expiresAt))
            $0[ProposalField.approverJSON] = .data(approverJSON)
            $0[ProposalField.shownSummary] = .object(GroupEntitySchema.object {
                $0["locale"] = .string(locale)
                $0["code"] = shown.code.map(ValueType.string) ?? .null
                $0["text"] = .string(shown.text)
                $0["display"] = .string(shown.display)
                $0["fingerprint"] = .string(shown.fingerprint)
                $0["gaps"] = Self.gapsValue(shown.gaps)
            })
        })
    }

    // MARK: proposal.approve and proposal.reject

    static var decideInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.proposalID] = ExploreContract.schema(type: "string")
            $0[ProposalField.approvalJSON] = ExploreContract.schema(
                type: "data",
                description: "The requester's own signed approval with fresh-authentication evidence over the issued challenge, as JSON bytes."
            )
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [ProposalField.proposalID, ProposalField.approvalJSON])
    }

    static var decideResultSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.proposalID] = ExploreContract.schema(type: "string")
            $0[ProposalField.status] = ExploreContract.schema(type: "string", description: "pending, signed, rejected, expired or failed.")
            $0[ProposalField.statusReason] = GroupEntitySchema.nullable("string", description: "A fixed code, or null.")
            $0[ProposalField.resultRef] = GroupEntitySchema.nullable("string", description: "Credential id, status list sequence, policy version or catalogue version, or null.")
        }, requiredKeys: [ProposalField.proposalID, ProposalField.status])
    }

    static func base64URLDecoded(_ text: String) -> Data? {
        var base64 = text.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 {
            base64.append("=")
        }
        return Data(base64Encoded: base64)
    }

    /// The person behind the approval was there when it was made, and what
    /// they answered was the nonce this cell issued for this proposal, this
    /// decision and this approver. The nonce is used up here, before the
    /// verifier is asked: an answer the verifier refuses cannot be tried
    /// again with the same nonce.
    func requireFreshAuth(
        _ approval: OrganizationApproval,
        proposalHash: Data,
        bound: Bound
    ) async throws {
        guard let evidence = approval.freshAuthEvidence else {
            throw GroupEntityCellError.refused("fresh_auth_required")
        }
        let verifier = bound.adapters.freshAuth
        guard verifier.isAvailable else {
            throw GroupEntityCellError.refused(RefusingFreshAuthVerifier.refusalCode)
        }
        let now = bound.context.now
        do {
            try write {
                try $0.nonces.redeem(
                    challenge: evidence.challenge, proposalHash: proposalHash, decision: approval.decision,
                    approverUUID: approval.approver.uuid, now: now)
            }
        } catch let refusal as GroupApprovalNonceRefusal {
            throw GroupEntityCellError.refused(refusal.rawValue)
        }
        let expected = evidence.challenge
        // Client data the cell can read must carry the same challenge. What
        // it cannot read is the verifier's to judge.
        if let clientDataJSON = evidence.clientDataJSON,
           let clientData = try? JSONSerialization.jsonObject(with: clientDataJSON) as? [String: Any] {
            guard let carried = clientData["challenge"] as? String,
                  Self.base64URLDecoded(carried) == expected else {
                throw GroupEntityCellError.refused(GroupApprovalNonceRefusal.challengeMismatch.rawValue)
            }
        }
        guard let performedAt = GroupDefinition.date(evidence.performedAt) else {
            throw GroupEntityCellError.refused("fresh_auth_stale")
        }
        let age = now.timeIntervalSince(performedAt)
        guard age >= 0 else {
            throw GroupEntityCellError.refused("fresh_auth_in_future")
        }
        guard age <= GroupApprovalChallenge.maximumAge else {
            throw GroupEntityCellError.refused("fresh_auth_stale")
        }
        guard await verifier.verify(
            evidence: evidence,
            expectedChallenge: expected,
            approver: approval.approver,
            now: now
        ) else {
            throw GroupEntityCellError.refused("fresh_auth_invalid")
        }
    }

    static func decisionValue(_ record: GroupProposalRecord) -> ValueType {
        .object(GroupEntitySchema.object {
            $0[ProposalField.proposalID] = .string(record.proposal.proposalID)
            $0[ProposalField.status] = .string(record.status.rawValue)
            $0[ProposalField.statusReason] = record.statusReason.map(ValueType.string) ?? .null
            $0[ProposalField.resultRef] = record.resultRef.map(ValueType.string) ?? .null
        })
    }

    /// Records one owner's decision on a proposal that waits. An approval
    /// that meets the policy's rule goes to the vault (or, for a catalogue,
    /// is applied here); a rejection ends the proposal.
    func decide(
        _ payload: Object,
        requester: Identity,
        view: VaultView,
        decision: OrganizationApprovalDecision
    ) async throws -> ValueType {
        let (ledger, bound) = try ready(view)
        let proposalID = try Self.text(payload, ProposalField.proposalID)
        let log = read { $0.log }
        guard let index = log.records.firstIndex(where: { $0.proposal.proposalID == proposalID }) else {
            throw GroupEntityCellError.refused("proposal_unknown")
        }
        let record = log.records[index]
        // 1. The proposal waits, and its time is not up.
        guard record.status == .pending else {
            throw GroupEntityCellError.refused(record.status == .expired ? "proposal_expired" : "proposal_not_pending")
        }
        guard case .data(let approvalJSON)? = payload[ProposalField.approvalJSON] else {
            throw GroupEntityCellError.invalidPayload("\(ProposalField.approvalJSON)_missing")
        }
        guard let approval = try? JSONDecoder().decode(OrganizationApproval.self, from: approvalJSON) else {
            throw GroupEntityCellError.invalidPayload("\(ProposalField.approvalJSON)_undecodable")
        }
        // 2. It is a decision on this proposal, and the decision the key
        //    that was called stands for.
        guard let proposalHash = try? record.proposal.proposalHash(),
              approval.proposalHash == proposalHash else {
            throw GroupEntityCellError.refused("approval_for_other_proposal")
        }
        guard approval.decision == decision else {
            throw GroupEntityCellError.refused("decision_mismatch")
        }
        // 3. It is the requester's own: the same key, whatever label each
        //    carries. It names the owner as the group holds the owner.
        guard let presented = Self.presented(requester),
              GroupKeyMaterial.same(approval.approver, presented) else {
            throw GroupEntityCellError.refused("approver_not_requester")
        }
        if let member = ledger.policy.members.first(where: { GroupKeyMaterial.same($0.identity, approval.approver) }),
           member.identity != approval.approver {
            throw GroupEntityCellError.refused(GroupEntityRefusal.ownerDescriptorLabelDiffers.rawValue)
        }
        // 4. It is signed with the approver's key.
        guard approval.signatureIsValid() else {
            throw GroupEntityCellError.refused("approval_signature_invalid")
        }
        // 5. One owner, one decision.
        guard record.approvals.contains(where: { $0.approver.uuid == approval.approver.uuid }) == false else {
            throw GroupEntityCellError.refused("already_decided")
        }
        // 6. The person was there, answering the nonce issued for this.
        try await requireFreshAuth(approval, proposalHash: proposalHash, bound: bound)
        let now = bound.context.now
        // The policy in force must count it: a member, in that role, valid
        // when it was made. An approval the vault would refuse is not kept,
        // because it would block every later bundle.
        do {
            _ = try GovernancePolicyEvaluator.decide(
                policy: ledger.policy,
                bundle: ApprovalBundle(proposal: record.proposal, approvals: [approval]),
                now: now
            )
        } catch GovernanceEvaluationError.clauseNotSatisfied {
        } catch GovernanceEvaluationError.rejected {
        } catch GovernanceEvaluationError.approverNotMember {
            throw GroupEntityCellError.refused("approver_not_owner")
        } catch GovernanceEvaluationError.approverLacksRole {
            throw GroupEntityCellError.refused("approver_lacks_role")
        } catch GovernanceEvaluationError.approverNotValidAt {
            throw GroupEntityCellError.refused("approver_not_valid_at")
        } catch {
            throw GroupEntityCellError.refused("approval_not_valid")
        }

        var next = log
        next.records[index].approvals.append(approval)
        if decision == .reject {
            next.records[index].status = .rejected
        }
        do {
            try next.append(
                decision == .approve ? GroupProposalEventKind.approved : GroupProposalEventKind.rejected,
                proposalID: proposalID,
                actorUUID: requester.uuid,
                detail: decision.rawValue,
                now: now
            )
        } catch {
            throw GroupEntityCellError.notReady(.logUndecodable)
        }
        try await persistLog(next)
        let content: Object = [ProposalField.proposalID: .string(proposalID)]
        guard decision == .approve else {
            emit(Self.proposalRejectedTopic, content)
            return Self.decisionValue(next.records[index])
        }
        emit(Self.proposalApprovedTopic, content)
        return Self.decisionValue(try await signIfSatisfied(proposalID: proposalID, ledger: ledger, bound: bound))
    }

    // MARK: Signing

    /// Stores a change to one record. The vault has already acted, or the
    /// proposal is over whatever storage says, so a store that does not
    /// answer leaves the change in memory for the next mutation to store.
    func settleRecord(
        _ proposalID: String,
        status: GroupProposalRecord.Status,
        reason: String?,
        resultRef: String?,
        kind: String,
        topic: String,
        bound: Bound
    ) async -> GroupProposalRecord? {
        var next = read { $0.log }
        guard let index = next.records.firstIndex(where: { $0.proposal.proposalID == proposalID }) else {
            return nil
        }
        next.records[index].status = status
        next.records[index].statusReason = reason
        next.records[index].resultRef = resultRef
        try? next.append(
            kind,
            proposalID: proposalID,
            actorUUID: uuid,
            detail: resultRef ?? reason ?? "",
            now: bound.context.now
        )
        do {
            try await persistLog(next)
        } catch {
            write { $0.log = next }
        }
        emit(topic, [ProposalField.proposalID: .string(proposalID)])
        return next.records[index]
    }

    /// What the vault signed, as the reference the record keeps: the
    /// credential's id, the status list's sequence or the policy's version.
    /// The signed bytes stay in the vault.
    static func resultReference(actionClass: String, answer: ValueType?) -> String? {
        guard case .object(let object)? = answer,
              case .data(let resultJSON)? = object[OrganizationVaultCell.ActionField.resultJSON] else {
            return nil
        }
        switch actionClass {
        case OrganizationActionClass.roleIssue, OrganizationActionClass.membershipAdmit:
            return (try? JSONDecoder().decode(VCClaim.self, from: resultJSON))?.id
        case OrganizationActionClass.roleRevoke, OrganizationActionClass.membershipRevoke:
            return (try? JSONDecoder().decode(OrganizationRoleStatusList.self, from: resultJSON)).map { String($0.sequence) }
        case OrganizationActionClass.policyAmend:
            return (try? JSONDecoder().decode(GovernancePolicy.self, from: resultJSON)).map { String($0.version) }
        default:
            return nil
        }
    }

    /// The credential the vault just issued, when the answer holds one.
    static func issuedCredential(_ answer: ValueType?) -> VCClaim? {
        guard case .object(let object)? = answer,
              case .data(let resultJSON)? = object[OrganizationVaultCell.ActionField.resultJSON] else {
            return nil
        }
        return try? JSONDecoder().decode(VCClaim.self, from: resultJSON)
    }

    /// Asks the vault to sign when the approvals recorded meet a rule of the
    /// policy in force. The vault decides again, on its own. A catalogue
    /// change is applied here instead. Call inside the gate.
    func signIfSatisfied(proposalID: String, ledger: Ledger, bound: Bound) async throws -> GroupProposalRecord {
        guard let record = read({ $0.log.records }).first(where: { $0.proposal.proposalID == proposalID }) else {
            throw GroupEntityCellError.refused("proposal_unknown")
        }
        guard record.status == .pending else { return record }
        // Every decision goes to the evaluator, rejections too, so a
        // rejection is a veto by the evaluator's rule and not only by the
        // record's status, which storage could have turned back to pending.
        let bundle = ApprovalBundle(proposal: record.proposal, approvals: record.approvals)
        do {
            _ = try GovernancePolicyEvaluator.decide(policy: ledger.policy, bundle: bundle, now: bound.context.now)
        } catch GovernanceEvaluationError.rejected {
            // A record that waits while it holds a rejection was not left so
            // by this cell. It is over, as the rejection said.
            return await settleRecord(
                proposalID,
                status: .rejected,
                reason: "rejected",
                resultRef: nil,
                kind: GroupProposalEventKind.rejected,
                topic: Self.proposalRejectedTopic,
                bound: bound
            ) ?? record
        } catch {
            // Not enough approvals yet, or something the sweep will end.
            return record
        }

        func over(_ status: GroupProposalRecord.Status, _ reason: String) async -> GroupProposalRecord {
            await settleRecord(
                proposalID,
                status: status,
                reason: reason,
                resultRef: nil,
                kind: status == .expired ? GroupProposalEventKind.expired : GroupProposalEventKind.failed,
                topic: status == .expired ? Self.proposalExpiredTopic : Self.proposalFailedTopic,
                bound: bound
            ) ?? record
        }

        if Self.isCatalogue(record.proposal, anchorID: bound.definition.anchor.id) {
            return try await applyCatalogue(record, bundle: bundle, ledger: ledger, bound: bound)
        }

        let answer: ValueType?
        do {
            let (vault, owner) = try await vault(bound)
            answer = try await vault.set(
                keypath: OrganizationVaultCellContract.sign,
                value: .object([
                    OrganizationVaultCell.ActionField.bundleJSON: .data(try JSONEncoder().encode(bundle)),
                    OrganizationVaultCell.ActionField.payloadJSON: .data(record.payloadJSON),
                ]),
                requester: owner
            )
        } catch let error as OrganizationVaultError {
            switch error {
            case .refused(.policyHashMismatch):
                return await over(.expired, "policy_changed")
            case .refused(.proposalExpired):
                return await over(.expired, "expired")
            case .payloadDoesNotMatchApprovedHash:
                return await over(.expired, "payload_changed")
            case .credentialAlreadyIssued:
                return await over(.failed, "credential_already_issued")
            case .credentialNotForThisVault:
                return await over(.failed, "credential_not_for_this_vault")
            case .nonceAlreadyUsed:
                // The vault has used this proposal. If its journal holds it,
                // it was signed and the log did not get to say so.
                let journal = (await vaultView(.bound(bound))).ledger?.journal.map(\.proposalHash) ?? []
                if let hash = try? record.proposal.proposalHash(), journal.contains(hash) {
                    return await settleRecord(
                        proposalID,
                        status: .signed,
                        reason: "reconciled",
                        resultRef: nil,
                        kind: GroupProposalEventKind.signed,
                        topic: Self.proposalSignedTopic,
                        bound: bound
                    ) ?? record
                }
                return await over(.failed, "nonce_already_used")
            case .signingInProgress:
                throw GroupEntityCellError.retry
            case .stateNotStored:
                throw GroupEntityCellError.persistenceUnavailable
            default:
                return await over(.failed, "vault_refused")
            }
        } catch OrganizationVaultCellError.invalidPayload(let code) {
            return await over(.failed, code)
        } catch {
            // Stopped, busy, not stored, not ready: the record waits.
            throw Self.mapped(error)
        }
        let settled = await settleRecord(
            proposalID,
            status: .signed,
            reason: nil,
            resultRef: Self.resultReference(actionClass: record.proposal.actionClass, answer: answer),
            kind: GroupProposalEventKind.signed,
            topic: Self.proposalSignedTopic,
            bound: bound
        ) ?? record
        // The holder is told, by whatever the host delivers with. What the
        // delivery answers changes nothing here: the holder can always fetch
        // the credential through `credentials.mine`.
        if record.proposal.actionClass == OrganizationActionClass.roleIssue
            || record.proposal.actionClass == OrganizationActionClass.membershipAdmit,
           let credential = Self.issuedCredential(answer),
           let recipient = record.recipient {
            _ = await bound.adapters.delivery.notify(GroupCredentialNotice(
                anchor: bound.definition.anchor,
                groupEndpoint: GroupEntityHost.endpoint(bound.definition.names.group),
                credentialID: credential.id,
                credentialType: bound.definition.credentialType,
                recipient: recipient
            ))
        }
        return settled
    }

    /// An approval can be recorded while the vault could not sign just then.
    /// Every mutation starts by asking again for what waits with enough
    /// approvals. Call inside the gate.
    func settle(_ view: VaultView) async {
        guard phase(view) == .ready, let ledger = view.ledger, let bound = view.bound else { return }
        for record in read({ $0.log.records }) where record.status == .pending {
            guard record.approvals.contains(where: { $0.decision == .approve }) else { continue }
            _ = try? await signIfSatisfied(proposalID: record.proposal.proposalID, ledger: ledger, bound: bound)
        }
    }
}
