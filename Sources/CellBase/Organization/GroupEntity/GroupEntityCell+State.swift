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
            $0[StateField.locale] = ExploreContract.schema(type: "string", description: "The language role, action and template labels are shown in.")
            $0[StateField.labelGaps] = ExploreContract.schema(type: "list", description: "Every label shown from another language, or as a placeholder: kind, id, locale, shownLocale.")
            $0[StateField.testHost] = ExploreContract.schema(type: "bool", description: "Present and true on a test host only.")
        }, requiredKeys: [StateField.phase, StateField.keyNote])
    }

    // MARK: Labels

    /// What the group's labels and summaries are named from: the CellBase
    /// labels, the catalogue in force (or `catalogue`), the policy in force,
    /// and the names of the policy's members. Never the message table.
    func labelContext(
        _ ledger: Ledger?,
        _ bound: Bound,
        catalogue: GroupRoleCatalogue? = nil,
        nextPolicy: GovernancePolicy? = nil,
        previousCatalogue: GroupRoleCatalogue? = nil,
        locale: String? = nil,
        journal: Bool = false,
        own: IdentityPublicKeyDescriptor? = nil
    ) -> GroupSummaryContext {
        var names: [String: String] = [:]
        var credentials: [String: GroupSummaryCredential] = [:]
        if let ledger {
            names = knownNames(ledger, nextPolicy: nextPolicy, own: own)
            for credential in ledger.credentials {
                let subject = credential.credentialSubject
                if case .string(let role)? = subject[OrganizationRoleCredential.Field.role],
                   case .string(let holder)? = subject["id"] {
                    credentials[credential.id] = GroupSummaryCredential(roleID: role, holder: holder)
                }
            }
        }
        return GroupSummaryContext(
            locale: locale ?? bound.definition.displayLocale,
            catalogue: catalogue ?? currentCatalogue(bound),
            policy: ledger?.policy,
            nextPolicy: nextPolicy,
            names: names,
            credentials: credentials,
            timeZoneID: bound.definition.timeZoneID,
            previousCatalogue: previousCatalogue,
            now: IdentityLinkProtocolService.iso8601(bound.context.now),
            journal: journal
        )
    }

    /// The names the group has for identities, by uuid and by DID. Only
    /// what the owners decided names anyone: the members of the policy in
    /// force (and `nextPolicy`), then each recipient of a role the vault
    /// signed, as the descriptor of that signed proposal named them. A
    /// proposal that was rejected, expired, failed or still waits names
    /// nobody, so a name one owner typed into a proposal the others turned
    /// down is never shown for that identity. The one exception is `own`:
    /// the recipient of the proposal being shown, so its own summary says
    /// who it names; anything the group decided overrides it.
    ///
    /// Later decisions override earlier ones, and the policy overrides a
    /// role's recipient. No name is made up: an identity the group has no
    /// name for is not in it, and is shown by its suffix.
    func knownNames(
        _ ledger: Ledger, nextPolicy: GovernancePolicy? = nil, own: IdentityPublicKeyDescriptor? = nil
    ) -> [String: String] {
        var names: [String: String] = [:]
        func set(_ descriptor: IdentityPublicKeyDescriptor) {
            guard let name = descriptor.displayName?.trimmingCharacters(in: .whitespacesAndNewlines),
                  name.isEmpty == false else {
                return
            }
            names[descriptor.uuid] = name
            if let did = GroupLabels.did(of: descriptor) {
                names[did] = name
            }
        }
        if let own {
            set(own)
        }
        for record in read({ $0.log.records }) where record.status == .signed {
            if let recipient = record.recipient {
                set(recipient)
            }
        }
        // The policy in force last, so that it decides over a proposed one.
        for policy in [nextPolicy, ledger.policy].compactMap({ $0 }) {
            policy.members.forEach { set($0.identity) }
        }
        return names
    }

    /// uuid to did:key for the identities the group has a key for: the
    /// members of the policy in force (and `nextPolicy`) and the founders.
    /// What `shortIdentity` shows a uuid by.
    func identityKeys(_ ledger: Ledger, _ bound: Bound, nextPolicy: GovernancePolicy? = nil) -> [String: String] {
        var keys = GroupLabels.identityKeys([ledger.policy, nextPolicy])
        for founder in bound.definition.founders where keys[founder.uuid] == nil {
            keys[founder.uuid] = GroupLabels.did(of: founder)
        }
        return keys
    }

    /// When the policy in force came into force: version 1 when the group
    /// was sealed (its `validFrom`, the time the vault records genesis at),
    /// a later version when the vault signed the amendment that made it. A
    /// policy's own `validFrom` is the time it was proposed, which can be
    /// days before it was approved.
    static func policyInForceSince(_ ledger: Ledger) -> String {
        ledger.journal.last {
            $0.actionClass == OrganizationActionClass.policyAmend && $0.payloadHash == ledger.policyHash
        }?.recordedAt ?? ledger.policy.validFrom
    }

    /// When an owner became one: when the vault signed the last amendment
    /// whose signed summary grants them the owner role; an owner no
    /// amendment granted it to (a founder) since the group was sealed.
    static func ownerSince(_ member: OrganizationMember, _ ledger: Ledger) -> String {
        let granted = "\(ledger.policy.ownerRoleID.rawValue) \(member.identity.uuid)"
        let row = ledger.journal.last { row in
            row.actionClass == OrganizationActionClass.policyAmend
                && (OrganizationSummary.decode(row.payloadSummary)?.list("granted").contains(granted) ?? false)
        }
        return row?.recordedAt ?? member.validFrom
    }

    /// What the vault's journal says about each credential: the entry that
    /// signed it and, for a revoked one, the entry that revoked it.
    struct CredentialHistory {
        var issued: [String: JournalRow] = [:]
        var revoked: [String: JournalRow] = [:]

        init(_ ledger: Ledger) {
            var byHash: [Data: JournalRow] = [:]
            for row in ledger.journal {
                if byHash[row.payloadHash] == nil {
                    byHash[row.payloadHash] = row
                }
                if row.actionClass == OrganizationActionClass.roleRevoke,
                   let summary = OrganizationSummary.decode(row.payloadSummary) {
                    for id in summary.list("credentials") where revoked[id] == nil {
                        revoked[id] = row
                    }
                }
            }
            for credential in ledger.credentials {
                if let hash = try? OrganizationRoleCredential.payloadHash(of: credential), let row = byHash[hash] {
                    issued[credential.id] = row
                }
            }
        }

        /// Oldest first, in the order the vault signed them; one the
        /// journal does not have keeps its place after those.
        func ordered(_ credentials: [VCClaim]) -> [VCClaim] {
            credentials.enumerated().sorted { first, second in
                let a = issued[first.element.id]?.sequence ?? Int.max
                let b = issued[second.element.id]?.sequence ?? Int.max
                return a == b ? first.offset < second.offset : a < b
            }.map(\.element)
        }
    }

    static func gapsValue(_ gaps: [GroupLabelGap]) -> ValueType {
        var seen: [GroupLabelGap] = []
        for gap in gaps where seen.contains(gap) == false {
            seen.append(gap)
        }
        return .list(seen.map { gap in
            .object(GroupEntitySchema.object {
                $0["kind"] = .string(gap.kind.rawValue)
                $0["id"] = .string(gap.id)
                $0["locale"] = .string(gap.locale)
                $0["shownLocale"] = gap.shownLocale.map(ValueType.string) ?? .null
            })
        })
    }

    /// A signed summary as text for the group's language (or `locale`),
    /// with what it takes to name it: for a catalogue proposal the proposed
    /// catalogue, and the one in force while the proposal is the next
    /// version, so a relabelled role is said; for an amendment the proposed
    /// policy.
    func summaryText(
        _ payloadSummary: String,
        payloadJSON: Data?,
        proposal: OrganizationActionProposal?,
        ledger: Ledger,
        bound: Bound,
        locale: String? = nil,
        journal: Bool = false,
        own: IdentityPublicKeyDescriptor? = nil
    ) -> GroupSummaryText {
        var catalogue: GroupRoleCatalogue?
        var previous: GroupRoleCatalogue?
        var next: GovernancePolicy?
        if let proposal, let payloadJSON {
            if Self.isCatalogue(proposal, anchorID: bound.definition.anchor.id) {
                if let payload = try? JSONDecoder().decode(GroupCataloguePayload.self, from: payloadJSON) {
                    catalogue = payload.catalogue
                    if payload.version == read({ $0.catalogue?.version ?? 0 }) + 1 {
                        previous = currentCatalogue(bound)
                    }
                }
            } else if proposal.actionClass == OrganizationActionClass.policyAmend {
                next = try? JSONDecoder().decode(GovernancePolicy.self, from: payloadJSON)
            }
        }
        return GroupLabels.shipped.render(
            payloadSummary, context: labelContext(
                ledger, bound, catalogue: catalogue, nextPolicy: next, previousCatalogue: previous, locale: locale,
                journal: journal, own: own))
    }

    // MARK: Sentences

    static func displayName(of descriptor: IdentityPublicKeyDescriptor, _ messages: GroupMessageTable) -> String {
        if let name = descriptor.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), name.isEmpty == false {
            return name
        }
        return messages.sentence(.identityShort, ["suffix": GroupLabels.identitySuffix(of: descriptor)])
    }

    /// An identity the group has no name for, by its suffix: the last four
    /// characters of its did:key, `keys` giving the DID of a uuid
    /// (`GroupLabels.identityName` says the same).
    static func shortIdentity(_ id: String, _ messages: GroupMessageTable, keys: [String: String] = [:]) -> String {
        messages.sentence(.identityShort, ["suffix": GroupLabels.identitySuffix(keys[id] ?? id)])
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
    ///
    /// `reader` is who reads it. When the group has one owner and that is
    /// the reader, `requires.all` is said as `requires.all-only-you`.
    static func requirementText(
        for actionClass: String,
        in policy: GovernancePolicy,
        _ messages: GroupMessageTable,
        reader: Identity? = nil,
        templates: [OwnershipAgreement] = OwnershipAgreement.templates
    ) -> (text: String, code: GroupMessageCode) {
        let readerIsTheOnlyOwner = reader.map { reader in
            policy.owners.count == 1 && policy.owners[0].uuid == reader.uuid
        } ?? false
        var options: [(text: String, code: GroupMessageCode)] = []
        for rule in rules(for: actionClass, in: policy) {
            for clause in rule.anyOf {
                var said: (text: String, code: GroupMessageCode)?
                for count in clause.requirements {
                    var found = requirement(count, actionClass: actionClass, in: policy, templates: templates)
                    if found.code == .requiresAll, readerIsTheOnlyOwner {
                        found.code = .requiresAllOnlyYou
                    }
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
            "date": Self.formatted(Self.policyInForceSince(ledger), .dateFormat, bound),
        ]))
        object[StateField.policyLabelCode] = .string(GroupMessageCode.policyLabel.rawValue)

        var owners = ValueTypeList()
        for member in policy.members where member.roles.contains(policy.ownerRoleID) {
            owners.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(member.identity.uuid)
                $0["name"] = .string(Self.displayName(of: member.identity, messages))
                $0["since"] = .string(messages.sentence(.ownerSince, [
                    "date": Self.formatted(Self.ownerSince(member, ledger), .dayMonthFormat, bound),
                ]))
                $0["sinceCode"] = .string(GroupMessageCode.ownerSince.rawValue)
            }))
        }
        object[StateField.owners] = .list(owners)

        // One row per action-class name, as CellBase names it: `role.issue`
        // and `role.revoke` share theirs. The requirement comes from the
        // rules that cover the class.
        let labels = GroupLabels.shipped
        let locale = bound.definition.displayLocale
        var gaps: [GroupLabelGap] = []
        var classes = [OrganizationActionClass.roleIssue, OrganizationActionClass.policyAmend]
        if policy.coversMembership {
            classes.append(OrganizationActionClass.membershipAdmit)
        }
        var agreement = ValueTypeList()
        for actionClass in classes {
            let name = labels.actionName(actionClass, locale: locale)
            if let gap = name.gap { gaps.append(gap) }
            let requires = Self.requirementText(for: actionClass, in: policy, messages)
            agreement.append(.object([
                "action": .string(name.text),
                "actionClass": .string(actionClass),
                "requires": .string(requires.text),
                "requiresCode": .string(requires.code.rawValue),
            ]))
        }
        object[StateField.agreement] = .list(agreement)

        var templates = ValueTypeList()
        for template in OwnershipAgreement.templates {
            let name = labels.templateName(template.templateID, locale: locale)
            if let gap = name.gap { gaps.append(gap) }
            templates.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(template.templateID)
                $0["label"] = .string(name.text)
            }))
        }
        object[StateField.agreementTemplates] = .list(templates)
        // What this requester has chosen and not yet proposed; otherwise the
        // template in force.
        let draft = self.draft(of: requester)
        object[StateField.selectedTemplate] =
            (draft.selectedTemplate ?? Self.templateID(of: policy)).map(ValueType.string) ?? .null
        object[StateField.newRole] = newRoleValue(draft.newRole, ledger: ledger, bound: bound)

        let roles = roleRows(ledger, bound, gaps: &gaps)
        object[StateField.roles] = .list(roles.rows)
        object[StateField.rolesCount] = .string(roles.count)
        object[StateField.rolesCountCode] = .string(roles.code.rawValue)

        let proposals = proposalRows(ledger: ledger, requester: requester, bound: bound, gaps: &gaps)
        object[StateField.proposals] = .list(proposals)
        object[StateField.hasProposals] = .bool(proposals.isEmpty == false)
        object[StateField.journal] = .list(journalRows(ledger: ledger, bound: bound, gaps: &gaps))
        object[StateField.locale] = .string(locale)
        object[StateField.labelGaps] = Self.gapsValue(gaps)
        return .object(object)
    }

    /// One row per issued credential, from the vault's ledger, oldest
    /// first. The holder is named as the group knows them, or by the last
    /// four characters of their DID; a revoked role says when and by whom.
    func roleRows(
        _ ledger: Ledger,
        _ bound: Bound,
        gaps: inout [GroupLabelGap]
    ) -> (rows: ValueTypeList, count: String, code: GroupMessageCode) {
        let messages = bound.messages
        let catalogue = currentCatalogue(bound)
        let locale = bound.definition.displayLocale
        let names = knownNames(ledger)
        let keys = identityKeys(ledger, bound)
        let history = CredentialHistory(ledger)
        let separator = messages.sentence(.detailSeparator)
        func people(_ uuids: [String]) -> String {
            uuids.map { names[$0] ?? Self.shortIdentity($0, messages, keys: keys) }
                .joined(separator: messages.sentence(.nameSeparator))
        }
        var rows = ValueTypeList()
        var active = 0
        var revokedCount = 0
        for credential in history.ordered(ledger.credentials) {
            let subject = credential.credentialSubject
            let isRevoked = ledger.revoked.contains(credential.id)
            let revocation = isRevoked ? history.revoked[credential.id] : nil
            if isRevoked {
                revokedCount += 1
            } else {
                active += 1
            }
            var detail: [String] = []
            if case .string(let role)? = subject[OrganizationRoleCredential.Field.role] {
                // The role's label, never its id.
                let name = GroupLabels.shipped.roleName(role, catalogue: catalogue, policy: ledger.policy, locale: locale)
                if let gap = name.gap { gaps.append(gap) }
                detail.append(name.text)
            }
            if case .string(let cohort)? = subject[OrganizationRoleCredential.Field.cohort] {
                detail.append(cohort)
            }
            if isRevoked == false, case .string(let until)? = subject[OrganizationRoleCredential.Field.validUntil] {
                detail.append(messages.sentence(.roleValidUntil, ["date": Self.formatted(until, .dateFormat, bound)]))
            }
            // Who approved it is in the journal entry that carries the hash
            // of this credential; who revoked it, in the one that revoked it.
            if let revocation, revocation.approverUUIDs.isEmpty == false {
                detail.append(messages.sentence(.roleRevokedBy, ["names": people(revocation.approverUUIDs)]))
            } else if let issued = history.issued[credential.id], issued.approverUUIDs.isEmpty == false {
                detail.append(messages.sentence(.roleGivenBy, ["names": people(issued.approverUUIDs)]))
            }
            var holder = messages.sentence(.holderUnknown)
            if case .string(let id)? = subject["id"] {
                holder = names[id] ?? Self.shortIdentity(id, messages, keys: keys)
            }
            var status: GroupMessageCode = .roleStatusActive
            var statusText = messages.sentence(.roleStatusActive)
            if isRevoked {
                if let revocation {
                    status = .roleStatusRevokedOn
                    statusText = messages.sentence(status, [
                        "date": Self.formatted(revocation.recordedAt, .dayMonthFormat, bound),
                    ])
                } else {
                    status = .roleStatusRevoked
                    statusText = messages.sentence(status)
                }
            }
            rows.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(credential.id)
                $0["holder"] = .string(holder)
                $0["status"] = .string(statusText)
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
        case OrganizationActionClass.membershipAdmit:
            return (.proposalTitleMembershipAdmit, [:])
        case OrganizationActionClass.membershipRevoke:
            return (.proposalTitleMembershipRevoke, [:])
        case OrganizationActionClass.policyAmend:
            if let next = try? JSONDecoder().decode(GovernancePolicy.self, from: record.payloadJSON) {
                return (.proposalTitlePolicyAmendVersion, ["version": String(next.version)])
            }
            return (.proposalTitlePolicyAmend, [:])
        default:
            return (.proposalTitlePolicyAmend, [:])
        }
    }

    /// The title of a proposal as an owner reads it. A policy change that
    /// only adds owners, only removes owners or only switches the ownership
    /// agreement is titled by what it does, from what the vault's summary
    /// says changes: who decides may change with it, because that follows
    /// from how many owners there are and what the agreement asks.
    func proposalTitle(
        _ record: GroupProposalRecord, ledger: Ledger, bound: Bound, gaps: inout [GroupLabelGap]
    ) -> (GroupMessageCode, [String: String]) {
        let titled = Self.title(of: record, anchorID: bound.definition.anchor.id)
        guard titled.0 == .proposalTitlePolicyAmendVersion,
              let next = try? JSONDecoder().decode(GovernancePolicy.self, from: record.payloadJSON),
              let summary = OrganizationSummary.decode(record.proposal.payloadSummary),
              Set(summary.args.keys).isSubset(of: ["from", "to", "granted", "withdrawn", "actions", "template"]) else {
            return titled
        }
        let owner = ledger.policy.ownerRoleID.rawValue + " "
        let granted = summary.list("granted")
        let withdrawn = summary.list("withdrawn")
        let template = summary.text("template")
        let messages = bound.messages
        func names(_ pairs: [String], in policy: GovernancePolicy) -> String {
            pairs.map { pair -> String in
                let uuid = String(pair.dropFirst(owner.count))
                return policy.members.first { $0.identity.uuid == uuid }.map { Self.displayName(of: $0.identity, messages) }
                    ?? Self.shortIdentity(uuid, messages, keys: identityKeys(ledger, bound, nextPolicy: next))
            }.joined(separator: messages.sentence(.nameSeparator))
        }
        var values = titled.1
        if template == nil, granted.isEmpty == false, withdrawn.isEmpty, granted.allSatisfy({ $0.hasPrefix(owner) }) {
            values["names"] = names(granted, in: next)
            return (.proposalTitleOwnerAdd, values)
        }
        if template == nil, withdrawn.isEmpty == false, granted.isEmpty, withdrawn.allSatisfy({ $0.hasPrefix(owner) }) {
            values["names"] = names(withdrawn, in: ledger.policy)
            return (.proposalTitleOwnerRemove, values)
        }
        if let template, granted.isEmpty, withdrawn.isEmpty {
            let name = GroupLabels.shipped.templateName(template, locale: bound.definition.displayLocale)
            if let gap = name.gap { gaps.append(gap) }
            values["template"] = name.text
            return (.proposalTitleAgreement, values)
        }
        return titled
    }

    /// The proposals that wait for a decision.
    func proposalRows(ledger: Ledger, requester: Identity, bound: Bound, gaps: inout [GroupLabelGap]) -> ValueTypeList {
        let messages = bound.messages
        let anchorID = bound.definition.anchor.id
        var rows = ValueTypeList()
        for record in read({ $0.log.records }) where record.status == .pending {
            let proposal = record.proposal
            let (titleCode, titleValues) = proposalTitle(record, ledger: ledger, bound: bound, gaps: &gaps)
            let approved = record.approvals.filter { $0.decision == .approve }.count
            var ruleText = messages.sentence(.proposalExpires, [
                "date": Self.formatted(proposal.expiresAt, .dateFormat, bound),
            ])
            var ruleCode = GroupMessageCode.proposalExpires
            if Self.rules(for: proposal.actionClass, in: ledger.policy).isEmpty == false {
                let requires = Self.requirementText(
                    for: proposal.actionClass, in: ledger.policy, messages, reader: requester)
                let name = GroupLabels.shipped.actionName(proposal.actionClass, locale: bound.definition.displayLocale)
                if let gap = name.gap { gaps.append(gap) }
                ruleCode = approved == 0 ? .proposalRuleNoneApproved : .proposalRule
                ruleText = messages.sentence(ruleCode, [
                    "rule": name.text,
                    "requires": requires.text,
                    "approved": String(approved),
                ]) + " " + ruleText
            }
            let hash = (try? proposal.proposalHash())?.base64EncodedString()
            let summary = summaryText(proposal.payloadSummary, payloadJSON: record.payloadJSON, proposal: proposal,
                                      ledger: ledger, bound: bound, own: record.recipient)
            gaps.append(contentsOf: summary.gaps)
            // Said as the vault's summary, in the language it is shown in.
            let intro = GroupLabels.shipped.sentence(
                "summary.intro", locale: bound.definition.displayLocale, gaps: &gaps)
            let first = rows.isEmpty
            rows.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(proposal.proposalID)
                // The owner surface heads the first card with «waiting for
                // approval», read in the row, so a renderer without root
                // data shows it and the approve and reject buttons.
                $0["first"] = .bool(first)
                $0["title"] = .string(messages.sentence(titleCode, titleValues))
                $0["titleCode"] = .string(titleCode.rawValue)
                $0["summary"] = .string(intro + " " + summary.display)
                $0["summaryCode"] = summary.code.map(ValueType.string) ?? .null
                $0["summaryFingerprint"] = .string(summary.fingerprint)
                $0["rule"] = .string(ruleText)
                $0["ruleCode"] = .string(ruleCode.rawValue)
                $0[ProposalField.proposalHash] = hash.map(ValueType.string) ?? .null
                $0[ProposalField.expiresAt] = .string(proposal.expiresAt)
                $0["decidedByRequester"] = .bool(record.approvals.contains { $0.approver.uuid == requester.uuid })
            }))
        }
        return rows
    }

    /// What has happened in the group, oldest first, one line per
    /// decision: the group's creation, each decision the vault signed with
    /// who approved it, each proposal still waiting, and each one that ended
    /// without a signature.
    func journalRows(ledger: Ledger, bound: Bound, gaps: inout [GroupLabelGap]) -> ValueTypeList {
        let messages = bound.messages
        let labels = GroupLabels.shipped
        let locale = bound.definition.displayLocale
        let catalogue = currentCatalogue(bound)
        let names = knownNames(ledger)
        let keys = identityKeys(ledger, bound)
        let nameSeparator = messages.sentence(.nameSeparator)
        let log = read { $0.log }
        func person(_ id: String) -> String { names[id] ?? Self.shortIdentity(id, messages, keys: keys) }
        func people(_ ids: [String]) -> String { ids.map(person).joined(separator: nameSeparator) }
        func role(_ id: String) -> String {
            let found = labels.roleName(id, catalogue: catalogue, policy: ledger.policy, locale: locale)
            if let gap = found.gap { gaps.append(gap) }
            return found.text
        }
        var entries: [(at: Date, order: Int, when: String, what: String, code: GroupMessageCode)] = []
        func add(_ when: String, _ code: GroupMessageCode, _ values: [String: String]) {
            entries.append((GroupDefinition.date(when) ?? .distantPast, entries.count, when, messages.sentence(code, values), code))
        }
        func shown(_ row: JournalRow) -> String {
            let record = log.records.first { (try? $0.proposal.proposalHash()) == row.proposalHash }
            let text = summaryText(row.payloadSummary, payloadJSON: record?.payloadJSON, proposal: record?.proposal,
                                   ledger: ledger, bound: bound, journal: true)
            gaps.append(contentsOf: text.gaps)
            return text.text
        }
        let credentials = Dictionary(ledger.credentials.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for row in ledger.journal {
            let summary = OrganizationSummary.decode(row.payloadSummary)
            let approvers = people(row.approverUUIDs)
            switch summary.flatMap({ OrganizationSummary.Code(rawValue: $0.code) }) {
            case .statusListGenesis?:
                // The vault signs the empty status list when the group is
                // created: the group's first line, with its first owners.
                let founders = bound.definition.founders.map { names[$0.uuid] ?? Self.displayName(of: $0, messages) }
                if founders.count == 1 {
                    // `names` too, for a group that words only `journal.genesis`.
                    add(row.recordedAt, .journalGenesisOneOwner, ["version": "1", "name": founders[0], "names": founders[0]])
                } else {
                    add(row.recordedAt, .journalGenesis, ["version": "1", "names": founders.joined(separator: nameSeparator)])
                }
            case .roleIssue?:
                add(row.recordedAt, .journalRoleIssued, [
                    "role": role(summary?.text("role") ?? "?"),
                    "holder": person(summary?.text("holder") ?? "?"),
                    "names": approvers,
                ])
            case .roleRevoke?:
                let ids = summary?.list("credentials") ?? []
                let known = ids.compactMap { credentials[$0] }
                guard known.count == ids.count, ids.isEmpty == false else {
                    add(row.recordedAt, .journalSigned, ["summary": shown(row), "names": approvers])
                    continue
                }
                for credential in known {
                    let subject = credential.credentialSubject
                    var roleID = "?"
                    var holder = "?"
                    if case .string(let id)? = subject[OrganizationRoleCredential.Field.role] { roleID = id }
                    if case .string(let id)? = subject["id"] { holder = id }
                    add(row.recordedAt, .journalRoleRevoked, ["role": role(roleID), "holder": person(holder), "names": approvers])
                }
            case .policyAmend?:
                add(row.recordedAt, .journalPolicyAmended, [
                    "version": summary?.text("to") ?? "?", "changes": shown(row), "names": approvers,
                ])
            default:
                add(row.recordedAt, .journalSigned, ["summary": shown(row), "names": approvers])
            }
        }
        // What waits, and what ended without a signature, by its title when
        // the title says what it is about (whom an owner change adds, which
        // version a policy becomes); otherwise by its summary as a journal
        // line, so a role or a member says who and which role.
        for record in log.records where record.status != .signed {
            let (titleCode, titleValues) = proposalTitle(record, ledger: ledger, bound: bound, gaps: &gaps)
            let title: String
            if titleValues.isEmpty {
                let text = summaryText(record.proposal.payloadSummary, payloadJSON: record.payloadJSON,
                                       proposal: record.proposal, ledger: ledger, bound: bound, journal: true,
                                       own: record.recipient)
                gaps.append(contentsOf: text.gaps)
                title = text.text
            } else {
                title = messages.sentence(titleCode, titleValues)
            }
            let id = record.proposal.proposalID
            func event(_ kind: String) -> GroupProposalEvent? {
                log.events.last { $0.proposalID == id && $0.kind == kind }
            }
            switch record.status {
            case .pending:
                add(event(GroupProposalEventKind.created)?.at ?? record.proposal.createdAt, .journalCreated, ["summary": title])
            case .rejected:
                let rejected = event(GroupProposalEventKind.rejected)
                add(rejected?.at ?? record.proposal.createdAt, .journalRejected, [
                    "actor": rejected.map { person($0.actorUUID) } ?? messages.sentence(.holderUnknown), "summary": title,
                ])
            case .expired:
                add(event(GroupProposalEventKind.expired)?.at ?? record.proposal.expiresAt, .journalExpired, ["summary": title])
            case .failed:
                add(event(GroupProposalEventKind.failed)?.at ?? record.proposal.createdAt, .journalFailed, ["summary": title])
            case .signed:
                continue   // the vault's journal has it
            }
        }
        entries.sort { ($0.at, $0.order) < ($1.at, $1.order) }
        var rows = ValueTypeList()
        for entry in entries {
            rows.append(.object(GroupEntitySchema.object {
                $0["when"] = .string(Self.formatted(entry.when, .dayMonthTimeFormat, bound))
                $0["what"] = .string(entry.what)
                $0["whatCode"] = .string(entry.code.rawValue)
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

    /// The `state` of `credentials.mine`, which the membership cell's
    /// `state` answers too.
    static var holderStateSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0["hasRevoked"] = ExploreContract.schema(type: "bool")
            $0["revokedNote"] = ExploreContract.schema(type: "string")
            $0["revokedNotes"] = ExploreContract.schema(
                type: "list",
                description: "revokedNote as a list of at most one row (note), empty when nothing is revoked: what the holder's surface lists, so a renderer without root data shows it too.")
            $0["roles"] = ExploreContract.schema(
                type: "list",
                description: "Oldest first: id, title, status, issuer, validity (each with its code) and revoked.")
        }, requiredKeys: ["hasRevoked", "revokedNote", "revokedNotes", "roles"])
    }

    static var credentialsMineSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[CredentialField.credentials] = ExploreContract.schema(
                type: "list",
                description: "One per credential the group issued to the requester's key: id, credentialJSON, revoked.")
            $0[CredentialField.state] = ExploreContract.schema(
                type: "object",
                description: "The same credentials as the holder reads them: hasRevoked, revokedNote, and roles (title, status, issuer, validity, each with its code).")
        }, requiredKeys: [CredentialField.credentials, CredentialField.state])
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
        guard phase == .ready, let ledger = view.ledger, let bound = view.bound else {
            throw owner ? Self.notReady(phase) : GroupEntityCellError.notReady(nil)
        }
        guard let did = try? IdentityLinkProtocolService.identity(from: presented).did() else {
            throw GroupEntityCellError.refused("requester_unknown")
        }
        var rows = ValueTypeList()
        var mine: [VCClaim] = []
        for credential in ledger.credentials {
            guard case .string(let subject)? = credential.credentialSubject["id"], subject == did,
                  let json = try? Self.jsonData(credential) else { continue }
            mine.append(credential)
            rows.append(.object(GroupEntitySchema.object {
                $0[CredentialField.id] = .string(credential.id)
                $0[CredentialField.credentialJSON] = .data(json)
                $0[CredentialField.revoked] = .bool(ledger.revoked.contains(credential.id))
            }))
        }
        guard owner || rows.isEmpty == false else {
            throw GroupEntityCellError.notReady(nil)
        }
        return .object([
            CredentialField.credentials: .list(rows),
            CredentialField.state: holderState(mine, ledger: ledger, bound: bound),
        ])
    }

    /// The holder's own roles as the holder reads them ("Mine roller"):
    /// oldest first, each with its label, whether it is valid or when it was
    /// revoked, who in the group approved it or revoked it, and how long it
    /// is or was valid. Only `credentials`, which are the requester's own,
    /// and the names of who approved are read. Which of the holder's cells
    /// rely on a role is the holder's to know, not the group's, and is not
    /// said.
    func holderState(_ credentials: [VCClaim], ledger: Ledger, bound: Bound) -> ValueType {
        let messages = bound.messages
        let labels = GroupLabels.shipped
        let locale = bound.definition.displayLocale
        let catalogue = currentCatalogue(bound)
        let names = knownNames(ledger)
        let keys = identityKeys(ledger, bound)
        let history = CredentialHistory(ledger)
        let group = bound.definition.displayName
        var gaps: [GroupLabelGap] = []
        func people(_ uuids: [String]) -> String {
            guard uuids.isEmpty == false else { return messages.sentence(.holderUnknown) }
            return uuids.map { names[$0] ?? Self.shortIdentity($0, messages, keys: keys) }
                .joined(separator: messages.sentence(.nameSeparator))
        }
        var rows = ValueTypeList()
        var note = ""
        var noteCode: GroupMessageCode?
        var latestRevocation: Date?
        var anyRevoked = false
        for credential in history.ordered(credentials) {
            let subject = credential.credentialSubject
            var roleID = "?"
            if case .string(let id)? = subject[OrganizationRoleCredential.Field.role] { roleID = id }
            let title = labels.roleName(roleID, catalogue: catalogue, policy: ledger.policy, locale: locale)
            if let gap = title.gap { gaps.append(gap) }
            let isRevoked = ledger.revoked.contains(credential.id)
            let revocation = isRevoked ? history.revoked[credential.id] : nil
            anyRevoked = anyRevoked || isRevoked
            var cohort: String?
            if case .string(let text)? = subject[OrganizationRoleCredential.Field.cohort] { cohort = text }
            var until = "?"
            if case .string(let text)? = subject[OrganizationRoleCredential.Field.validUntil] {
                until = Self.formatted(text, .dateFormat, bound)
            }
            let status: GroupMessageCode
            var statusValues: [String: String] = [:]
            let issuer: GroupMessageCode
            let issuerNames: String
            let validity: GroupMessageCode
            if isRevoked {
                if let revocation {
                    status = .roleStatusRevokedOn
                    statusValues["date"] = Self.formatted(revocation.recordedAt, .dayMonthFormat, bound)
                    issuer = .myRoleIssuerRevoked
                    issuerNames = people(revocation.approverUUIDs)
                    if let at = GroupDefinition.date(revocation.recordedAt), latestRevocation.map({ at >= $0 }) ?? true {
                        latestRevocation = at
                        noteCode = .myRoleRevokedNote
                        note = messages.sentence(.myRoleRevokedNote, [
                            "group": group, "role": title.text,
                            "date": Self.formatted(revocation.recordedAt, .dateFormat, bound),
                        ])
                    }
                } else {
                    status = .roleStatusRevoked
                    issuer = .myRoleIssuer
                    issuerNames = people(history.issued[credential.id]?.approverUUIDs ?? [])
                }
                validity = cohort == nil ? .myRoleValidityRevoked : .myRoleValidityRevokedCohort
            } else {
                status = .myRoleStatusValid
                issuer = .myRoleIssuer
                issuerNames = people(history.issued[credential.id]?.approverUUIDs ?? [])
                validity = cohort == nil ? .myRoleValidity : .myRoleValidityCohort
            }
            var validityValues = ["date": until]
            if let cohort { validityValues["cohort"] = cohort }
            rows.append(.object(GroupEntitySchema.object {
                $0["id"] = .string(credential.id)
                $0["title"] = .string(title.text)
                $0["status"] = .string(messages.sentence(status, statusValues))
                $0["statusCode"] = .string(status.rawValue)
                $0["issuer"] = .string(messages.sentence(issuer, ["group": group, "names": issuerNames]))
                $0["issuerCode"] = .string(issuer.rawValue)
                $0["validity"] = .string(messages.sentence(validity, validityValues))
                $0["validityCode"] = .string(validity.rawValue)
                $0["revoked"] = .bool(isRevoked)
            }))
        }
        return .object(GroupEntitySchema.object {
            $0["hasRevoked"] = .bool(anyRevoked)
            $0["revokedNote"] = .string(note)
            $0["revokedNoteCode"] = noteCode.map { .string($0.rawValue) } ?? .null
            // The note as a row: «Mine roller» lists it, so a renderer that
            // has no root data shows it (no condition on root data).
            $0["revokedNotes"] = .list(anyRevoked ? [.object(GroupEntitySchema.object { $0["note"] = .string(note) })] : [])
            $0["roles"] = .list(rows)
            $0[StateField.locale] = .string(locale)
            $0[StateField.labelGaps] = Self.gapsValue(gaps)
        })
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
