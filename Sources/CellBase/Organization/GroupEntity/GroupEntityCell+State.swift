// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// What the group cell shows its owners: `state` and `log`. Every sentence is
// rendered from the group's message table, in the group's own time zone, and
// carries its code next to it. No sentence is written here.

extension GroupEntityCell {
    static var stateSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[StateField.phase] = ExploreContract.schema(type: "string")
            $0[StateField.refusal] = GroupEntitySchema.nullable("string", description: "A fixed code, or null.")
            $0[StateField.stopped] = ExploreContract.schema(type: "bool")
            $0[StateField.keyNote] = ExploreContract.schema(type: "string")
            $0[StateField.keyNoteCode] = GroupEntitySchema.nullable("string", description: "The message code of keyNote, or null when it is empty.")
            $0[StateField.keyIsExportable] = GroupEntitySchema.nullable("bool")
            $0[StateField.keyKind] = ExploreContract.schema(type: "string")
            $0[StateField.sealHash] = GroupEntitySchema.nullable("string", description: "Base64.")
            $0[StateField.genesisOpen] = ExploreContract.schema(type: "bool")
            $0[StateField.genesis] = GroupEntitySchema.nullable("object", description: "Before the group exists: as genesis.seal.")
            $0[StateField.hasProposals] = ExploreContract.schema(type: "bool")
            $0[StateField.proposals] = ExploreContract.schema(type: "list")
            $0[StateField.policyLabel] = ExploreContract.schema(type: "string")
            $0[StateField.policyLabelCode] = ExploreContract.schema(type: "string")
            $0[StateField.owners] = ExploreContract.schema(type: "list")
            $0[StateField.agreement] = ExploreContract.schema(type: "list")
            $0[StateField.agreementTemplates] = ExploreContract.schema(type: "list")
            $0[StateField.selectedTemplate] = GroupEntitySchema.nullable("string")
            $0[StateField.rolesCount] = ExploreContract.schema(type: "string")
            $0[StateField.rolesCountCode] = ExploreContract.schema(type: "string")
            $0[StateField.roles] = ExploreContract.schema(type: "list")
            $0[StateField.journal] = ExploreContract.schema(type: "list")
            $0[StateField.newRole] = ExploreContract.schema(type: "object", description: "The requester's own draft for a new role.")
            $0[StateField.catalogue] = ExploreContract.schema(type: "object", description: "The roles the group gives, and the version of that decision.")
            $0[StateField.anchor] = ExploreContract.schema(type: "string")
            $0[StateField.trustTier] = ExploreContract.schema(type: "string", description: "pinned, same_node or externally_anchored.")
            $0[StateField.testHost] = ExploreContract.schema(type: "bool", description: "Present and true on a test host only.")
        }, requiredKeys: [StateField.phase, StateField.keyNote])
    }

    // MARK: Sentences

    static func displayName(of descriptor: IdentityPublicKeyDescriptor, _ messages: GroupMessageTable) -> String {
        if let name = descriptor.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), name.isEmpty == false {
            return name
        }
        return shortIdentity(descriptor.uuid, messages)
    }

    static func shortIdentity(_ uuid: String, _ messages: GroupMessageTable) -> String {
        messages.sentence(.identityShort, ["suffix": String(uuid.suffix(4))])
    }

    /// Dates are shown in the group's own time zone, in the group's pattern.
    static func formatted(_ iso: String, _ pattern: GroupMessageCode, _ bound: Bound) -> String {
        guard let date = GroupDefinition.date(iso) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: bound.definition.timeZoneID) ?? TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = bound.messages.pattern(for: pattern)
        return formatter.string(from: date)
    }

    /// The template the policy says it was built from.
    static func templateID(of policy: GovernancePolicy) -> String? {
        policy.evidence.first { $0.kind == OwnershipAgreement.evidenceKind }?.reference
    }

    /// What one role count of a clause needs, as a code. The owner role is
    /// counted by the template's quorum for the action class when the clause
    /// asks exactly what the template asks; a moderator role (one a rule for
    /// `membership.*` requires) by its count; any other role is unknown
    /// until its label is shown (iteration 6, localized-labels).
    static func requirement(
        _ count: RoleCount,
        actionClass: String,
        in policy: GovernancePolicy,
        templates: [OwnershipAgreement] = OwnershipAgreement.templates
    ) -> (code: GroupMessageCode, count: Int?) {
        if count.role == policy.ownerRoleID {
            let template = templateID(of: policy).flatMap { id in
                templates.first { $0.templateID == id }
            }
            let quorum = actionClass == OrganizationActionClass.policyAmend ? template?.governance : template?.roles
            if let quorum, quorum.required(ownerCount: policy.owners.count) == count.minimum {
                switch quorum.kind {
                case .one: return (.requiresOne, nil)
                case .all: return (.requiresAll, nil)
                case .atLeast: break
                }
            }
            switch count.minimum {
            case 1: return (.requiresOne, nil)
            case 2: return (.requiresTwo, nil)
            case 3: return (.requiresThree, nil)
            default: return count.minimum > 3 ? (.requiresCount, count.minimum) : (.requiresUnknown, nil)
            }
        }
        if policy.moderatorRoleIDs.contains(count.role) {
            if count.minimum == 1 { return (.requiresModeratorOne, nil) }
            return count.minimum > 1 ? (.requiresModeratorCount, count.minimum) : (.requiresUnknown, nil)
        }
        return (.requiresUnknown, nil)
    }

    /// What it takes for the group to act on `actionClass`, said from the
    /// action class and the roles: every clause of every rule that covers
    /// the class (the evaluator's filter), either one enough. Rule ids play
    /// no part, so renaming them changes no word. The code is the one
    /// requirement's code when there is one, otherwise `requires.either` or
    /// `requires.both`. `templates` is where the template the policy names
    /// is looked up; only a test passes another list.
    static func requirementText(
        for actionClass: String,
        in policy: GovernancePolicy,
        _ messages: GroupMessageTable,
        templates: [OwnershipAgreement] = OwnershipAgreement.templates
    ) -> (text: String, code: GroupMessageCode) {
        var options: [(text: String, code: GroupMessageCode)] = []
        for rule in rules(for: actionClass, in: policy) {
            for clause in rule.anyOf {
                var said: (text: String, code: GroupMessageCode)?
                for count in clause.requirements {
                    let found = requirement(count, actionClass: actionClass, in: policy, templates: templates)
                    let text = messages.sentence(found.code, found.count.map { ["count": String($0)] } ?? [:])
                    said = said.map { (messages.sentence(.requiresBoth, ["first": $0.text, "second": text]), .requiresBoth) }
                        ?? (text, found.code)
                }
                if let said, options.contains(where: { $0.text == said.text }) == false {
                    options.append(said)
                }
            }
        }
        guard var result = options.first else {
            return (messages.sentence(.requiresUnknown), .requiresUnknown)
        }
        for option in options.dropFirst() {
            result = (messages.sentence(.requiresEither, ["first": result.text, "second": option.text]), .requiresEither)
        }
        return result
    }

    /// Every rule of the policy in force that covers an action class, with
    /// the filter the evaluator uses.
    static func rules(for actionClass: String, in policy: GovernancePolicy) -> [SigningRule] {
        policy.rules(covering: actionClass)
    }

    // MARK: state

    /// The group as an owner sees it. Refused and store-failed states carry
    /// four fields (five on a test host) and nothing from stored state.
    func stateValue(for requester: Identity, view: VaultView) -> ValueType {
        let phase = self.phase(view)
        let messages = view.bound?.messages ?? .neutralEnglish
        let software = view.keyIsExportable == true
        var object = GroupEntitySchema.object {
            $0[StateField.phase] = .string(phase.name)
            $0[StateField.keyNote] = .string(software ? messages.sentence(.keyNoteSoftware) : "")
            $0[StateField.keyNoteCode] = software ? .string(GroupMessageCode.keyNoteSoftware.rawValue) : .null
            if view.isTestHost {
                $0[StateField.testHost] = .bool(true)
            }
        }
        switch phase {
        case .refused(let code):
            object[StateField.refusal] = .string(code.rawValue)
            return .object(object)
        case .storeFailed:
            object[StateField.refusal] = .null
            return .object(object)
        case .awaitingGenesis, .ready:
            break
        }
        guard let bound = view.bound else {
            object[StateField.phase] = .string(Phase.refused(.notRegistered).name)
            object[StateField.refusal] = .string(GroupEntityRefusal.notRegistered.rawValue)
            return .object(object)
        }
        object[StateField.anchor] = .string(bound.definition.anchor.id)
        object[StateField.trustTier] = .string(bound.adapters.ledgerAnchoring.tier(for: bound.definition.trust).rawValue)
        object[StateField.stopped] = .bool(view.stopped)
        object[StateField.catalogue] = catalogueValue(bound)
        if phase == .awaitingGenesis {
            object[StateField.genesis] = genesisValue(bound) ?? .null
            object[StateField.hasProposals] = .bool(false)
            object[StateField.proposals] = .list([])
            object[StateField.owners] = .list([])
            object[StateField.agreement] = .list([])
            object[StateField.roles] = .list([])
            object[StateField.journal] = .list([])
            return .object(object)
        }
        guard let ledger = view.ledger else {
            // A ready phase without a ledger is not shown as ready.
            object = GroupEntitySchema.object {
                $0[StateField.phase] = .string(Phase.refused(.vaultUnreachable).name)
                $0[StateField.refusal] = .string(GroupEntityRefusal.vaultUnreachable.rawValue)
                $0[StateField.keyNote] = object[StateField.keyNote]
                $0[StateField.keyNoteCode] = object[StateField.keyNoteCode]
                if view.isTestHost {
                    $0[StateField.testHost] = .bool(true)
                }
            }
            return .object(object)
        }
        let policy = ledger.policy
        object[StateField.keyIsExportable] = view.keyIsExportable.map(ValueType.bool) ?? .null
        object[StateField.keyKind] = .string(software ? Self.softwareKeyKind : Self.custodyKeyKind)
        object[StateField.sealHash] = view.sealHash.map(ValueType.string) ?? .null
        object[StateField.genesisOpen] = .bool(view.genesisOpen)
        object[StateField.policyLabel] = .string(messages.sentence(.policyLabel, [
            "version": String(policy.version),
            "date": Self.formatted(policy.validFrom, .dateFormat, bound),
        ]))
        object[StateField.policyLabelCode] = .string(GroupMessageCode.policyLabel.rawValue)

        var owners = ValueTypeList()
        for member in policy.members where member.roles.contains(policy.ownerRoleID) {
            owners.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(member.identity.uuid)
                $0["name"] = .string(Self.displayName(of: member.identity, messages))
                $0["since"] = .string(messages.sentence(.ownerSince, [
                    "date": Self.formatted(member.validFrom, .dayMonthFormat, bound),
                ]))
                $0["sinceCode"] = .string(GroupMessageCode.ownerSince.rawValue)
            }))
        }
        object[StateField.owners] = .list(owners)

        let roleRule = Self.requirementText(for: OrganizationActionClass.roleIssue, in: policy, messages)
        let governanceRule = Self.requirementText(for: OrganizationActionClass.policyAmend, in: policy, messages)
        var rows = [
            (GroupMessageCode.actionRole, roleRule),
            (GroupMessageCode.actionOwner, governanceRule),
            (GroupMessageCode.actionAgreement, governanceRule),
        ]
        if policy.coversMembership {
            rows.append((.actionMembership, Self.requirementText(for: OrganizationActionClass.membershipAdmit, in: policy, messages)))
        }
        var agreement = ValueTypeList()
        for (action, requires) in rows {
            agreement.append(.object([
                "action": .string(messages.sentence(action)),
                "actionCode": .string(action.rawValue),
                "requires": .string(requires.text),
                "requiresCode": .string(requires.code.rawValue),
            ]))
        }
        object[StateField.agreement] = .list(agreement)

        var templates = ValueTypeList()
        for template in OwnershipAgreement.templates {
            let code = GroupMessageCode.template(template.templateID)
            templates.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(template.templateID)
                $0["label"] = .string(code.map { messages.sentence($0) } ?? template.templateID)
                $0["labelCode"] = code.map { .string($0.rawValue) } ?? .null
            }))
        }
        object[StateField.agreementTemplates] = .list(templates)
        // What this requester has chosen and not yet proposed; otherwise the
        // template in force.
        let draft = self.draft(of: requester)
        object[StateField.selectedTemplate] =
            (draft.selectedTemplate ?? Self.templateID(of: policy)).map(ValueType.string) ?? .null
        object[StateField.newRole] = newRoleValue(draft.newRole, ledger: ledger, bound: bound)

        let roles = Self.roleRows(ledger, bound)
        object[StateField.roles] = .list(roles.rows)
        object[StateField.rolesCount] = .string(roles.count)
        object[StateField.rolesCountCode] = .string(roles.code.rawValue)

        let proposals = proposalRows(ledger: ledger, requester: requester, bound: bound)
        object[StateField.proposals] = .list(proposals)
        object[StateField.hasProposals] = .bool(proposals.isEmpty == false)
        object[StateField.journal] = .list(journalRows(ledger: ledger, bound: bound))
        return .object(object)
    }

    /// One row per issued credential, from the vault's ledger.
    static func roleRows(_ ledger: Ledger, _ bound: Bound) -> (rows: ValueTypeList, count: String, code: GroupMessageCode) {
        let messages = bound.messages
        let names = Dictionary(
            ledger.policy.members.map { ($0.identity.uuid, displayName(of: $0.identity, messages)) },
            uniquingKeysWith: { first, _ in first }
        )
        let separator = messages.sentence(.detailSeparator)
        var rows = ValueTypeList()
        var active = 0
        var revokedCount = 0
        for credential in ledger.credentials {
            let subject = credential.credentialSubject
            let isRevoked = ledger.revoked.contains(credential.id)
            if isRevoked {
                revokedCount += 1
            } else {
                active += 1
            }
            var detail: [String] = []
            if case .string(let role)? = subject[OrganizationRoleCredential.Field.role] {
                detail.append(role)
            }
            if case .string(let cohort)? = subject[OrganizationRoleCredential.Field.cohort] {
                detail.append(cohort)
            }
            if isRevoked == false, case .string(let until)? = subject[OrganizationRoleCredential.Field.validUntil] {
                detail.append(messages.sentence(.roleValidUntil, ["date": formatted(until, .dateFormat, bound)]))
            }
            // Who approved it is in the journal entry that carries the hash
            // of this credential.
            if let hash = try? OrganizationRoleCredential.payloadHash(of: credential),
               let entry = ledger.journal.first(where: { $0.payloadHash == hash }) {
                let approvers = entry.approverUUIDs.map { names[$0] ?? shortIdentity($0, messages) }
                if approvers.isEmpty == false {
                    detail.append(messages.sentence(.roleGivenBy, [
                        "names": approvers.joined(separator: messages.sentence(.nameSeparator)),
                    ]))
                }
            }
            var holder = messages.sentence(.holderUnknown)
            if case .string(let id)? = subject["id"] {
                holder = id
            }
            let status: GroupMessageCode = isRevoked ? .roleStatusRevoked : .roleStatusActive
            rows.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(credential.id)
                $0["holder"] = .string(holder)
                $0["status"] = .string(messages.sentence(status))
                $0["statusCode"] = .string(status.rawValue)
                $0["detail"] = .string(detail.joined(separator: separator))
                $0["revocable"] = .bool(isRevoked == false)
            }))
        }
        let activeCode: GroupMessageCode = active == 1 ? .rolesCountOne : .rolesCountMany
        var count = messages.sentence(activeCode, ["count": String(active)])
        var code = activeCode
        if revokedCount > 0 {
            count = messages.sentence(.rolesCountWithRevoked, ["active": count, "count": String(revokedCount)])
            code = .rolesCountWithRevoked
        }
        return (rows, count, code)
    }

    /// The title of a proposal, as a code with its values.
    static func title(of record: GroupProposalRecord, anchorID: String) -> (GroupMessageCode, [String: String]) {
        let proposal = record.proposal
        if isCatalogue(proposal, anchorID: anchorID) {
            return (.proposalTitleCatalogue, [:])
        }
        switch proposal.actionClass {
        case OrganizationActionClass.roleIssue:
            return (.proposalTitleRoleIssue, [:])
        case OrganizationActionClass.roleRevoke:
            return (.proposalTitleRoleRevoke, [:])
        case OrganizationActionClass.policyAmend:
            if let next = try? JSONDecoder().decode(GovernancePolicy.self, from: record.payloadJSON) {
                return (.proposalTitlePolicyAmendVersion, ["version": String(next.version)])
            }
            return (.proposalTitlePolicyAmend, [:])
        default:
            return (.proposalTitlePolicyAmend, [:])
        }
    }

    /// The proposals that wait for a decision.
    func proposalRows(ledger: Ledger, requester: Identity, bound: Bound) -> ValueTypeList {
        let messages = bound.messages
        let anchorID = bound.definition.anchor.id
        var rows = ValueTypeList()
        for record in read({ $0.log.records }) where record.status == .pending {
            let proposal = record.proposal
            let (titleCode, titleValues) = Self.title(of: record, anchorID: anchorID)
            let approved = record.approvals.filter { $0.decision == .approve }.count
            var ruleText = messages.sentence(.proposalExpires, [
                "date": Self.formatted(proposal.expiresAt, .dateFormat, bound),
            ])
            var ruleCode = GroupMessageCode.proposalExpires
            if Self.rules(for: proposal.actionClass, in: ledger.policy).isEmpty == false {
                let requires = Self.requirementText(for: proposal.actionClass, in: ledger.policy, messages)
                ruleText = messages.sentence(.proposalRule, [
                    "rule": messages.ruleName(forActionClass: proposal.actionClass),
                    "requires": requires.text,
                    "approved": String(approved),
                ]) + " " + ruleText
                ruleCode = .proposalRule
            }
            let hash = (try? proposal.proposalHash())?.base64EncodedString()
            rows.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(proposal.proposalID)
                $0["title"] = .string(messages.sentence(titleCode, titleValues))
                $0["titleCode"] = .string(titleCode.rawValue)
                $0["summary"] = .string(proposal.payloadSummary)
                $0["rule"] = .string(ruleText)
                $0["ruleCode"] = .string(ruleCode.rawValue)
                $0[ProposalField.proposalHash] = hash.map(ValueType.string) ?? .null
                $0[ProposalField.expiresAt] = .string(proposal.expiresAt)
                $0["decidedByRequester"] = .bool(record.approvals.contains { $0.approver.uuid == requester.uuid })
            }))
        }
        return rows
    }

    /// What has happened in the group, oldest first: what the vault signed,
    /// from its journal, and what the owners proposed and decided, from the
    /// group's own log.
    func journalRows(ledger: Ledger, bound: Bound) -> ValueTypeList {
        let messages = bound.messages
        let names = Dictionary(
            ledger.policy.members.map { ($0.identity.uuid, Self.displayName(of: $0.identity, messages)) },
            uniquingKeysWith: { first, _ in first }
        )
        let log = read { $0.log }
        var entries: [(at: Date, order: Int, when: String, what: String, code: GroupMessageCode?)] = []
        for entry in ledger.journal {
            entries.append((
                GroupDefinition.date(entry.recordedAt) ?? .distantPast,
                entries.count,
                entry.recordedAt,
                entry.payloadSummary,
                nil
            ))
        }
        for event in log.events {
            let summary = log.records.first { $0.proposal.proposalID == event.proposalID }?.proposal.payloadSummary ?? ""
            let actor = names[event.actorUUID] ?? Self.shortIdentity(event.actorUUID, messages)
            let code: GroupMessageCode
            switch event.kind {
            case GroupProposalEventKind.created: code = .journalCreated
            case GroupProposalEventKind.approved: code = .journalApproved
            case GroupProposalEventKind.rejected: code = .journalRejected
            case GroupProposalEventKind.expired: code = .journalExpired
            case GroupProposalEventKind.failed: code = .journalFailed
            default: continue   // signed and genesis are in the vault's journal
            }
            let what = messages.sentence(code, ["actor": actor, "summary": summary])
            entries.append((GroupDefinition.date(event.at) ?? .distantPast, entries.count, event.at, what, code))
        }
        entries.sort { ($0.at, $0.order) < ($1.at, $1.order) }
        var rows = ValueTypeList()
        for entry in entries {
            rows.append(.object(GroupEntitySchema.object {
                $0["when"] = .string(Self.formatted(entry.when, .dayMonthTimeFormat, bound))
                $0["what"] = .string(entry.what)
                $0["whatCode"] = entry.code.map { .string($0.rawValue) } ?? .null
            }))
        }
        return rows
    }

    // MARK: log

    static var logSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.intact] = ExploreContract.schema(type: "bool", description: "The events' hash chain verifies.")
            $0[ProposalField.events] = ExploreContract.schema(type: "list", description: "One per transition, each carrying the hash of the one before.")
            $0[ProposalField.records] = ExploreContract.schema(type: "list", description: "One per proposal, with the decisions made on it.")
        }, requiredKeys: [ProposalField.intact, ProposalField.events, ProposalField.records])
    }

    func logValue() -> ValueType {
        let log = read { $0.log }
        var events = ValueTypeList()
        for event in log.events {
            events.append(.object(GroupEntitySchema.object {
                $0["sequence"] = .integer(event.sequence)
                $0["at"] = .string(event.at)
                $0["kind"] = .string(event.kind)
                $0[ProposalField.proposalID] = event.proposalID.map(ValueType.string) ?? .null
                $0["actorUUID"] = .string(event.actorUUID)
                $0["detail"] = .string(event.detail)
            }))
        }
        var records = ValueTypeList()
        for record in log.records {
            let proposal = record.proposal
            var approvals = ValueTypeList()
            for approval in record.approvals {
                approvals.append(.object(GroupEntitySchema.object {
                    $0["approverUUID"] = .string(approval.approver.uuid)
                    $0["decision"] = .string(approval.decision.rawValue)
                    $0["approvedAt"] = .string(approval.approvedAt)
                }))
            }
            let hash = (try? proposal.proposalHash())?.base64EncodedString()
            let proposalJSON = try? Self.jsonData(proposal)
            records.append(.object(GroupEntitySchema.object {
                $0[ProposalField.proposalID] = .string(proposal.proposalID)
                $0[ProposalField.proposalHash] = hash.map(ValueType.string) ?? .null
                $0[ProposalField.proposalJSON] = proposalJSON.map(ValueType.data) ?? .null
                $0["actionClass"] = .string(proposal.actionClass)
                $0[ProposalField.summary] = .string(proposal.payloadSummary)
                $0["proposerUUID"] = .string(proposal.proposer.uuid)
                $0["createdAt"] = .string(proposal.createdAt)
                $0[ProposalField.expiresAt] = .string(proposal.expiresAt)
                $0[ProposalField.status] = .string(record.status.rawValue)
                $0[ProposalField.statusReason] = record.statusReason.map(ValueType.string) ?? .null
                $0[ProposalField.resultRef] = record.resultRef.map(ValueType.string) ?? .null
                $0["approvals"] = .list(approvals)
            }))
        }
        return .object(GroupEntitySchema.object {
            $0[ProposalField.intact] = .bool(log.isIntact())
            $0[ProposalField.events] = .list(events)
            $0[ProposalField.records] = .list(records)
        })
    }

    // MARK: credentials.mine

    static var credentialsMineSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[CredentialField.credentials] = ExploreContract.schema(
                type: "list",
                description: "One per credential the group issued to the requester's key: id, credentialJSON, revoked.")
        }, requiredKeys: [CredentialField.credentials])
    }

    /// The credentials whose subject is the requester's own key. Nothing
    /// about any other holder, and nothing at all while the group is not
    /// ready. The key is open to anyone who proves a key, so why the group
    /// is not ready is told only to whom `state` tells it: a founder, or an
    /// owner. Everyone else gets one answer for every phase that is not ready.
    ///
    /// A requester who is not an owner and holds nothing from the group
    /// gets that same answer when the group is ready: the answer tells a
    /// stranger nothing about the group or its holders. Whether the group is
    /// ready is public anyway, through the open `status.list`.
    func credentialsMine(_ presented: IdentityPublicKeyDescriptor) async throws -> ValueType {
        let view = await startedView()
        let phase = self.phase(view)
        let owner = isOwner(presented, view: view)
        guard phase == .ready, let ledger = view.ledger else {
            throw owner ? Self.notReady(phase) : GroupEntityCellError.notReady(nil)
        }
        guard let did = try? IdentityLinkProtocolService.identity(from: presented).did() else {
            throw GroupEntityCellError.refused("requester_unknown")
        }
        var rows = ValueTypeList()
        for credential in ledger.credentials {
            guard case .string(let subject)? = credential.credentialSubject["id"], subject == did,
                  let json = try? Self.jsonData(credential) else { continue }
            rows.append(.object(GroupEntitySchema.object {
                $0[CredentialField.id] = .string(credential.id)
                $0[CredentialField.credentialJSON] = .data(json)
                $0[CredentialField.revoked] = .bool(ledger.revoked.contains(credential.id))
            }))
        }
        guard owner || rows.isEmpty == false else {
            throw GroupEntityCellError.notReady(nil)
        }
        return .object([CredentialField.credentials: .list(rows)])
    }

    // MARK: status.list

    static var statusListSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[StatusListField.statusListJSON] = ExploreContract.schema(
                type: "data", description: "The signed status list, as JSON bytes. A mirror relies on these and the statement beside them alone.")
            $0[StatusListField.freshnessJSON] = ExploreContract.schema(
                type: "data", description: "The group's signed statement that the list is current, and since when, as JSON bytes.")
            $0[StatusListField.issuerDID] = ExploreContract.schema(type: "string")
            $0[StatusListField.organizationAnchorID] = ExploreContract.schema(type: "string")
            $0[StatusListField.sequence] = ExploreContract.schema(type: "integer")
            $0[StatusListField.heartbeatSeconds] = ExploreContract.schema(
                type: "integer", description: "How often the group's own node offers the list again, in seconds.")
        }, requiredKeys: [
            StatusListField.statusListJSON,
            StatusListField.freshnessJSON,
            StatusListField.issuerDID,
            StatusListField.organizationAnchorID,
            StatusListField.sequence,
            StatusListField.heartbeatSeconds,
        ])
    }

    /// The group's signed status list, for anyone who proves a key: it is
    /// signed public data, names nobody, and is what a node that relies on
    /// the group mirrors. Served while the vault is ready, stopped or not:
    /// a stop halts the group's actions, it does not revoke its roles.
    ///
    /// The list is served only when it is the group's own: signed by the
    /// definition's custodian key, for the group's anchor, with the
    /// custodian's signed statement that it is the current list
    /// (`GroupStatusFreshness`). While there is no such list, an owner is
    /// told why and everyone else gets the one answer a group that is not
    /// ready gives.
    ///
    /// The key is open, as the design has it (§8), so whether the group is
    /// ready is public here: a group that is ready has a list, and the list
    /// says how many revocations it has made, by sequence and opaque ids.
    /// `credentials.mine` does not tell a stranger more than this key does.
    func statusListValue(_ presented: IdentityPublicKeyDescriptor) async throws -> ValueType {
        let view = await startedView()
        let phase = self.phase(view)
        let owner = isOwner(presented, view: view)
        guard phase == .ready, let ledger = view.ledger, let bound = view.bound else {
            throw owner ? Self.notReady(phase) : GroupEntityCellError.notReady(nil)
        }
        let list = ledger.statusList
        guard let issuerDID = try? IdentityLinkProtocolService.did(for: bound.definition.custodianKey),
              list.issuerDID == issuerDID,
              list.organizationAnchorID == bound.definition.anchor.id,
              list.signatureIsValid(),
              let freshnessJSON = ledger.statusFreshnessJSON,
              let freshness = try? JSONDecoder().decode(GroupStatusFreshness.self, from: freshnessJSON),
              freshness.isAbout(list),
              freshness.signatureIsValid() else {
            throw owner ? GroupEntityCellError.notReady(.statusListInvalid) : GroupEntityCellError.notReady(nil)
        }
        let heartbeat = Int(bound.context.heartbeatInterval.rounded(.up))
        return .object(GroupEntitySchema.object {
            $0[StatusListField.statusListJSON] = .data(ledger.statusListJSON)
            $0[StatusListField.freshnessJSON] = .data(freshnessJSON)
            $0[StatusListField.issuerDID] = .string(list.issuerDID)
            $0[StatusListField.organizationAnchorID] = .string(list.organizationAnchorID)
            $0[StatusListField.sequence] = .integer(list.sequence)
            $0[StatusListField.heartbeatSeconds] = .integer(max(heartbeat, 1))
        })
    }
}
