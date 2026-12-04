// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// The role catalogue as group state. The definition gives the first one.
// After genesis the owners change it by decision under the policy's
// governance rule, with the same proposal, nonce and approval machinery as
// everything else. The vault signs nothing for it: the cell applies a
// decision the evaluator accepts, stores the approvals with it, and verifies
// them again whenever it starts.
//
// A catalogue proposal is made by the cell, not by the vault. It names the
// group's anchor with a suffix as its organization, so the vault refuses it
// as a proposal for another organization should it ever be given one, and
// it hashes its payload under a domain of its own.

/// What a catalogue decision applies: the whole catalogue, for one group, as
/// the next version after the one in force.
struct GroupCataloguePayload: Codable, Equatable, Sendable {
    var anchorID: String
    var version: Int
    var catalogue: GroupRoleCatalogue
}

/// The catalogue the owners decided on, with what proves it.
struct GroupCatalogueState: Codable, Equatable, Sendable {
    var version: Int
    /// The canonical payload bytes the proposal's payload hash is over.
    var payloadJSON: Data
    /// The proposal and the approvals that carried it.
    var bundle: ApprovalBundle
    /// The policy the approvals were counted under.
    var policyJSON: Data
    var appliedAt: String

    var payload: GroupCataloguePayload? {
        try? JSONDecoder().decode(GroupCataloguePayload.self, from: payloadJSON)
    }

    var catalogue: GroupRoleCatalogue? { payload?.catalogue }
}

extension GroupEntityCell {
    /// What a catalogue proposal adds to the group's anchor to name itself.
    static let catalogueAudienceSuffix = "#role-catalogue"
    static let catalogueHashDomain = "haven.group.role-catalogue.v1\n"
    static let catalogueProposalLifetime: TimeInterval = 7 * 86_400

    static func isCatalogue(_ proposal: OrganizationActionProposal, anchorID: String) -> Bool {
        proposal.organizationAnchorID == anchorID + catalogueAudienceSuffix
    }

    static func cataloguePayloadHash(_ payloadJSON: Data) -> Data {
        var message = Data(catalogueHashDomain.utf8)
        message.append(payloadJSON)
        return Data(SHA256.hash(data: message))
    }

    /// The catalogue in force: the owners' last decision, or the definition's.
    func currentCatalogue(_ bound: Bound) -> GroupRoleCatalogue {
        read { $0.catalogue }?.catalogue ?? bound.definition.initialRoles
    }

    /// The catalogue in force, for a reader outside the cell such as the
    /// host's `trust.list`; nil when the cell holds no group.
    func catalogueInForce() async -> GroupRoleCatalogue? {
        guard let bound = await binding().bound else { return nil }
        return currentCatalogue(bound)
    }

    /// The catalogue in force: each role with its labels per language and
    /// the one shown in the group's language.
    func catalogueValue(_ bound: Bound) -> ValueType {
        let catalogue = currentCatalogue(bound)
        let locale = bound.definition.displayLocale
        var roles = ValueTypeList()
        var mode = "open"
        if case .closed(let list) = catalogue {
            mode = "closed"
            for role in list {
                var labels = Object()
                for (language, text) in role.labels {
                    labels[language] = .string(text)
                }
                let shown = GroupLabels.shipped.roleName(role.id, catalogue: catalogue, locale: locale)
                roles.append(.object([
                    "id": .string(role.id),
                    "label": .string(shown.text),
                    "labels": .object(labels),
                ]))
            }
        }
        return .object(GroupEntitySchema.object {
            $0[ProposalField.mode] = .string(mode)
            $0[ProposalField.roles] = .list(roles)
            $0["version"] = .integer(read { $0.catalogue?.version ?? 0 })
        })
    }

    static var catalogueInputSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[ProposalField.mode] = ExploreContract.schema(type: "string", description: "closed (the default) or open.")
            $0[ProposalField.roles] = ExploreContract.schema(type: "list", description: "closed: every role the group gives, each with id and labels (language tag to label, unique per language).")
            $0[purposeField] = ExploreContract.schema(type: "string", description: "Optional. One of the group's purposes.")
        }, requiredKeys: [])
    }

    private static func catalogue(from payload: Object) throws -> GroupRoleCatalogue {
        var mode = "closed"
        switch payload[ProposalField.mode] {
        case nil, .null?:
            break
        case .string(let text)?:
            mode = text
        default:
            throw GroupEntityCellError.invalidPayload("mode_invalid")
        }
        let catalogue: GroupRoleCatalogue
        switch mode {
        case "open":
            guard payload[ProposalField.roles] == nil || payload[ProposalField.roles] == .null else {
                throw GroupEntityCellError.invalidPayload("catalogue_invalid")
            }
            catalogue = .open
        case "closed":
            guard case .list(let values)? = payload[ProposalField.roles] else {
                throw GroupEntityCellError.invalidPayload("roles_missing")
            }
            var roles: [GroupRole] = []
            for value in values {
                guard case .object(let row) = value,
                      case .string(let id)? = row["id"],
                      case .object(let given)? = row["labels"] else {
                    throw GroupEntityCellError.invalidPayload("catalogue_invalid")
                }
                var labels: [String: String] = [:]
                for (language, text) in given {
                    guard case .string(let label) = text else {
                        throw GroupEntityCellError.invalidPayload("catalogue_invalid")
                    }
                    labels[language] = label
                }
                roles.append(GroupRole(id: id, labels: labels))
            }
            catalogue = .closed(roles)
        default:
            throw GroupEntityCellError.invalidPayload("mode_invalid")
        }
        do {
            try catalogue.validate()
        } catch GroupDefinitionError.duplicateRoleLabel {
            throw GroupEntityCellError.invalidPayload("role_label_duplicate")
        } catch {
            throw GroupEntityCellError.invalidPayload("catalogue_invalid")
        }
        return catalogue
    }

    /// Proposes the whole next catalogue. Nothing changes until the owners
    /// the governance rule asks for have approved it.
    func proposeCatalogue(_ payload: Object, requester: Identity, view: VaultView) async throws -> ValueType {
        let (ledger, bound) = try ready(view)
        // A catalogue change is decided as a policy change: under the
        // amendment rule.
        let proposer = try storedMember(requester, actingOn: OrganizationActionClass.policyAmend, view: view)
        guard read({ $0.log.records }).filter({ $0.status == .pending }).count < Self.maximumPendingProposals else {
            throw GroupEntityCellError.refused("too_many_pending")
        }
        let catalogue = try Self.catalogue(from: payload)
        guard catalogue != currentCatalogue(bound) else {
            throw GroupEntityCellError.refused("nothing_to_amend")
        }
        let anchorID = bound.definition.anchor.id
        let version = read { $0.catalogue?.version ?? 0 } + 1
        // Language neutral: the version and the role ids. The labels are
        // in the payload, and are shown from it.
        let summary: String
        switch catalogue {
        case .open:
            summary = OrganizationSummary(code: .catalogueOpen, args: ["version": .text(String(version))]).encoded()
        case .closed(let roles):
            summary = OrganizationSummary(code: .catalogue, args: [
                "version": .text(String(version)), "roles": .list(roles.map(\.id)),
            ]).encoded()
        }
        let payloadJSON: Data
        do {
            payloadJSON = try CanonicalPayloadEncoder.data(for: GroupCataloguePayload(
                anchorID: anchorID, version: version, catalogue: catalogue))
        } catch {
            throw GroupEntityCellError.invalidPayload("catalogue_invalid")
        }
        let now = bound.context.now
        var nonce = Data(count: 32)
        for index in nonce.indices {
            nonce[index] = UInt8.random(in: UInt8.min...UInt8.max)
        }
        let audience = anchorID + Self.catalogueAudienceSuffix
        let proposal = OrganizationActionProposal(
            organizationAnchorID: audience,
            policyHash: ledger.policyHash,
            actionClass: OrganizationActionClass.policyAmend,
            payloadHash: Self.cataloguePayloadHash(payloadJSON),
            payloadSummary: summary,
            audience: audience,
            createdAt: IdentityLinkProtocolService.iso8601(now),
            expiresAt: IdentityLinkProtocolService.iso8601(now.addingTimeInterval(Self.catalogueProposalLifetime)),
            nonce: nonce,
            proposer: proposer
        )
        return try await record(proposal, payloadJSON: payloadJSON, requester: requester, ledger: ledger, bound: bound)
    }

    /// Applies a catalogue decision the evaluator has accepted, with the
    /// approvals, in one verified write. Storage that does not take it leaves
    /// the proposal waiting, and the next mutation tries again.
    func applyCatalogue(
        _ record: GroupProposalRecord,
        bundle: ApprovalBundle,
        ledger: Ledger,
        bound: Bound
    ) async throws -> GroupProposalRecord {
        let proposalID = record.proposal.proposalID
        let current = read { $0.catalogue?.version ?? 0 }
        func over(_ status: GroupProposalRecord.Status, _ reason: String) async -> GroupProposalRecord {
            await settleRecord(
                proposalID, status: status, reason: reason, resultRef: nil,
                kind: status == .expired ? GroupProposalEventKind.expired : GroupProposalEventKind.failed,
                topic: status == .expired ? Self.proposalExpiredTopic : Self.proposalFailedTopic,
                bound: bound
            ) ?? record
        }
        guard Self.cataloguePayloadHash(record.payloadJSON) == record.proposal.payloadHash,
              let payload = try? JSONDecoder().decode(GroupCataloguePayload.self, from: record.payloadJSON),
              payload.anchorID == bound.definition.anchor.id,
              (try? payload.catalogue.validate()) != nil else {
            return await over(.failed, "payload_changed")
        }
        guard payload.version == current + 1 else {
            return await over(.expired, "catalogue_changed")
        }
        guard let policyJSON = try? Self.jsonData(ledger.policy) else {
            throw GroupEntityCellError.persistenceUnavailable
        }
        let now = bound.context.now
        let state = GroupCatalogueState(
            version: payload.version,
            payloadJSON: record.payloadJSON,
            bundle: bundle,
            policyJSON: policyJSON,
            appliedAt: IdentityLinkProtocolService.iso8601(now)
        )
        var next = read { $0.log }
        guard let index = next.records.firstIndex(where: { $0.proposal.proposalID == proposalID }) else {
            throw GroupEntityCellError.refused("proposal_unknown")
        }
        next.records[index].status = .signed
        next.records[index].statusReason = nil
        next.records[index].resultRef = String(payload.version)
        do {
            try next.append(
                GroupProposalEventKind.signed, proposalID: proposalID, actorUUID: uuid,
                detail: String(payload.version), now: now)
        } catch {
            throw GroupEntityCellError.notReady(.logUndecodable)
        }
        try await persistLog(next, catalogue: state)
        emit(Self.proposalSignedTopic, [ProposalField.proposalID: .string(proposalID)])
        return next.records[index]
    }

    /// True when the stored catalogue is the last one the log says was
    /// applied. Both are written in one store, so a log whose newest applied
    /// catalogue decision is not the stored one, or a stored catalogue the
    /// log never applied, means one of them was removed or put back.
    static func catalogueMatchesLog(_ state: GroupCatalogueState?, log: GroupProposalLog, anchorID: String) -> Bool {
        var newest: (version: Int, proposal: OrganizationActionProposal)?
        for record in log.records where record.status == .signed && isCatalogue(record.proposal, anchorID: anchorID) {
            guard let payload = try? JSONDecoder().decode(GroupCataloguePayload.self, from: record.payloadJSON) else {
                return false
            }
            if payload.version > (newest?.version ?? 0) {
                newest = (payload.version, record.proposal)
            }
        }
        guard let newest else { return state == nil }
        guard let state, state.version == newest.version,
              let held = try? state.bundle.proposal.proposalHash(),
              let applied = try? newest.proposal.proposalHash() else {
            return false
        }
        return held == applied
    }

    /// True when a stored catalogue decision holds: its payload is this
    /// group's, its proposal names it, its approvals meet a rule of a policy
    /// this group has had, at the time it was applied.
    static func verify(_ state: GroupCatalogueState, ledger: Ledger, definition: GroupDefinition) -> Bool {
        let anchorID = definition.anchor.id
        let proposal = state.bundle.proposal
        guard let payload = state.payload,
              payload.anchorID == anchorID,
              payload.version == state.version,
              state.version >= 1,
              (try? payload.catalogue.validate()) != nil,
              isCatalogue(proposal, anchorID: anchorID),
              proposal.audience == anchorID + catalogueAudienceSuffix,
              proposal.actionClass == OrganizationActionClass.policyAmend,
              proposal.payloadHash == cataloguePayloadHash(state.payloadJSON),
              state.bundle.approvals.allSatisfy({ $0.decision == .approve }),
              let policy = try? JSONDecoder().decode(GovernancePolicy.self, from: state.policyJSON),
              let policyHash = try? policy.policyHash(),
              proposal.policyHash == policyHash,
              let appliedAt = GroupDefinition.date(state.appliedAt) else {
            return false
        }
        // The policy is one this group has had: its first, or one the vault
        // signed as an amendment.
        let initial = try? definition.initialPolicy().policyHash()
        let known = policyHash == initial || ledger.journal.contains {
            $0.actionClass == OrganizationActionClass.policyAmend && $0.payloadHash == policyHash
        }
        guard known else { return false }
        return (try? GovernancePolicyEvaluator.decide(policy: policy, bundle: state.bundle, now: appliedAt)) != nil
    }
}
