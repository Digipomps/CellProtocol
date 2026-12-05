// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The names a group's two cells share with their callers. Cell keys are
// relative to the reference label: a surface that references the group cell
// with label `group` reads `group.state`, and the cell registers `state`.
// Nothing here names a group: which cells these are is in `GroupNames`.

/// Keys of the cell that holds a group's organization vault. Reference label
/// `vault`.
public enum OrganizationVaultCellContract {
    /// Surface path = `label + "." + key`.
    public static let label = "vault"

    // Owner proof only. No template grant covers these keys.
    public static let state = "state"
    public static let ledger = "ledger"
    public static let genesis = "genesis"
    public static let propose = "propose"
    public static let sign = "sign"
    public static let ownerOnlyReads: Set<String> = [state, ledger]
    public static let ownerOnlyMutations: Set<String> = [genesis, propose, sign]

    // Operator template: the node owner, and nobody else.
    public static let operatorAdmission = "admission.operator"
    public static let operateState = "operate.state"
    public static let operateStop = "operate.stop"
    public static let operateResume = "operate.resume"
    /// The three grants of the operator template. It reads no owner names,
    /// roles or journal.
    public static let operatorKeys: [String] = [operateState, operateStop, operateResume]
}

/// Keys of the cell the owners of a group act through. Reference label `group`.
public enum GroupEntityContract {
    /// Surface path = `label + "." + key`.
    public static let label = "group"

    // Open before admission. Both require proof of key control.
    public static let admission = "admission.admitted"
    public static let describeIdentity = "identity.describe"
    /// The credentials the group issued to the requester's own key. Open,
    /// with proof of key control; nothing about any other holder.
    public static let credentialsMine = "credentials.mine"
    /// The group's signed status list: issuer DID, anchor, sequence and
    /// revoked credential ids, no names. Open, with proof of key control,
    /// so a node that relies on the group can mirror it
    /// (`GroupStatusMirror`).
    public static let statusList = "status.list"

    public static let state = "state"
    public static let log = "log"
    public static let genesisSeal = "genesis.seal"

    public static let genesisCreate = "genesis.create"
    public static let proposalCreate = "proposal.create"
    /// Asks the cell for the single-use nonce an approval or a rejection of
    /// one proposal must be answered with. Owners only.
    public static let proposalChallenge = "proposal.challenge"
    public static let proposalApprove = "proposal.approve"
    public static let proposalReject = "proposal.reject"
    public static let ownerPropose = "owner.propose"
    public static let agreementPropose = "agreement.propose"
    public static let agreementTemplateSet = "agreement.template.set"
    public static let roleRevoke = "role.revoke"
    public static let roleNew = "role.new"
    public static let newRoleRecipientSet = "newRole.recipient.set"
    public static let newRoleValidUntilSet = "newRole.validUntil.set"
    public static let newRoleRoleSet = "newRole.role.set"
    public static let newRoleCohortSet = "newRole.cohort.set"
    public static let newRoleSubmit = "newRole.submit"
    public static let newRoleCancel = "newRole.cancel"
    /// Proposes a new role catalogue, decided by the owners under the
    /// governance rule. The vault signs nothing for it.
    public static let cataloguePropose = "catalogue.propose"

    /// Answered before an Agreement exists.
    public static let openKeys: [String] = [admission, describeIdentity, credentialsMine, statusList]
    /// Granted `r---` by the template.
    ///
    /// No `receipt` key. The design's §8 lists one, read, for ledger-tier
    /// groups; it is left out on purpose, and the node directory is the
    /// single source of a founding receipt: a founder reads it in their own
    /// row of `groups.mine` on `cell:///Groups` and holds it against the
    /// live ledger with `groups.verify` there. A receipt is the node owner's
    /// signature over the node ledger, and the directory is the node owner's
    /// cell and the ledger's one writer. Served by the group cell, which the
    /// group's own cell owner owns, it would need a second path that signs
    /// as the node owner, and it would come from the very cell whose ledger
    /// record it is meant to check. A caller who asks the group cell for
    /// `receipt` is refused as for any key the cell does not have (contract
    /// fixture `group.unknown-key.get-receipt`).
    public static let readKeys: [String] = [state, log, genesisSeal]
    /// Granted `-w--` by the template.
    public static let writeKeys: [String] = [
        genesisCreate,
        proposalCreate,
        proposalChallenge,
        proposalApprove,
        proposalReject,
        ownerPropose,
        agreementPropose,
        agreementTemplateSet,
        roleRevoke,
        roleNew,
        newRoleRecipientSet,
        newRoleValidUntilSet,
        newRoleRoleSet,
        newRoleCohortSet,
        newRoleSubmit,
        newRoleCancel,
        cataloguePropose,
    ]

    /// What a purpose a set payload names may end in, after the group's own
    /// purpose prefix.
    public static let purposeNames: [String] = [
        "owns-cells",
        "vault",
        "genesis",
        "owners",
        "roles",
        "revoke",
        "approve",
        "owner-surface",
        "ownership-agreement",
        "owner-onboarding",
    ]

    /// A set payload may carry `purposeRef`. Anything outside this set is
    /// refused with `purpose_unknown`. The prefix is the group's own, from
    /// its definition.
    public static func acceptedPurposes(prefix: String) -> Set<String> {
        Set(purposeNames.map { prefix + $0 })
    }

    public static let unknownPurpose = "purpose://prompt.unknown"
}

/// Keys of the cell a group's moderators admit and remove members through.
/// Reference label `membership`.
///
/// Purpose access-in-agreement (iteration 6).
///
/// Its template grants the keys to propose, approve and reject
/// `membership.admit` and `membership.revoke`, to read the requester's own
/// proposals that wait, and to read the requester's own roles (`state`,
/// «Mine roller»), and nothing else. Its one condition is the cell's own
/// answer to "is this requester, proving its key, a moderator or a holder"
/// (`admission.agreement`): a member of the policy in force with a role a
/// rule for `membership.*` names (`GovernancePolicy.membershipCellMember`,
/// `admission.admitted`), or the subject of a credential the group issued
/// to that key. Every key asks again for itself at every call: the
/// moderators' keys `admission.admitted`, `state` the holder's own
/// credentials, so a holder reaches no moderator key and a moderator sees
/// no one's roles but their own. The group cell's template is not changed
/// by it: owners only.
public enum GroupMembershipContract {
    /// Surface path = `label + "." + key`.
    public static let label = "membership"

    /// The label the holder's surface «Mine roller» reads this cell by:
    /// `myRole.state.roles` and `myRole.state.revokedNotes`
    /// (`GroupSurface.myRoles`).
    public static let holderLabel = "myRole"

    /// Open before admission: is the requester a moderator. Proof of key
    /// control required. Every moderator key asks it again.
    public static let admission = "admission.admitted"

    /// Open before admission: the probe the template's condition reads. True
    /// for a moderator (`admission`) and for a holder of a credential the
    /// group issued to the requester's key. Proof of key control required.
    public static let admissionAgreement = "admission.agreement"

    /// The requester's own proposals that wait. Moderators only.
    public static let proposalsMine = "proposals.mine"

    /// The requester's own roles as the holder reads them: the `state` of
    /// the group cell's `credentials.mine`, and nothing else. Holders only.
    public static let state = "state"

    public static let admitPropose = "admit.propose"
    public static let revokePropose = "revoke.propose"
    public static let proposalChallenge = "proposal.challenge"
    public static let proposalApprove = "proposal.approve"
    public static let proposalReject = "proposal.reject"

    public static let openKeys: [String] = [admission, admissionAgreement]
    /// Granted `r---` by the template.
    public static let readKeys: [String] = [proposalsMine, state]
    /// Granted `-w--` by the template.
    public static let writeKeys: [String] = [
        admitPropose,
        revokePropose,
        proposalChallenge,
        proposalApprove,
        proposalReject,
    ]

    /// What a purpose a set payload names may end in, after the group's own
    /// purpose prefix.
    public static let purposeNames: [String] = ["access-in-agreement"]

    public static func acceptedPurposes(prefix: String) -> Set<String> {
        Set(purposeNames.map { prefix + $0 })
    }

    /// The action classes the cell reaches. A proposal of any other class
    /// is unknown to it.
    public static let actionClasses: [String] = GovernancePolicy.membershipCellActionClasses

    /// The holder check `state` and the template's condition ask: true when
    /// a credential the group issued, revoked or not, has as its subject
    /// (`credentialSubject.id`) the did:key of `presented`'s key, the same
    /// match `credentials.mine` makes. The key decides: the uuid and the
    /// label take no part. False for a key that has no did:key. The caller
    /// has proven the requester's key control. Python and Go decide the
    /// same (`group.membership-contract`, `holder`).
    public static func isHolder(_ presented: IdentityPublicKeyDescriptor, issuedSubjectIDs: [String]) -> Bool {
        guard let did = try? IdentityLinkProtocolService.identity(from: presented).did() else { return false }
        return issuedSubjectIDs.contains(did)
    }

    /// The subject ids of `credentials`, as `isHolder` reads them: each
    /// credential's `credentialSubject.id` when it is a string.
    public static func issuedSubjectIDs(_ credentials: [VCClaim]) -> [String] {
        credentials.compactMap { credential in
            if case .string(let subject)? = credential.credentialSubject["id"] { return subject }
            return nil
        }
    }

    /// The template's condition (`admission.agreement`) in a ready group,
    /// as `policy` and the credentials it issued decide it: a moderator
    /// (`GovernancePolicy.membershipCellMember`, `admission.admitted`) or a
    /// holder (`isHolder`). Python and Go decide the same
    /// (`group.membership-contract`, `agreementAdmitted`).
    public static func agreementAdmits(
        _ presented: IdentityPublicKeyDescriptor,
        policy: GovernancePolicy,
        issuedSubjectIDs: [String]
    ) -> Bool {
        policy.membershipCellMember(presented) != nil || isHolder(presented, issuedSubjectIDs: issuedSubjectIDs)
    }
}

/// Fixed refusal codes. No case carries a value, so nothing from an unverified
/// snapshot can reach a reader.
public enum GroupEntityRefusal: String, Codable, Sendable, CaseIterable {
    case deploymentMissing = "deployment_missing"
    case cellOwnerUnavailable = "cell_owner_unavailable"
    case cellOwnerNotExpected = "cell_owner_not_expected"
    case custodianUnavailable = "custodian_unavailable"
    case custodianKeyNotExpected = "custodian_key_not_expected"
    case softwareKeyNotAllowed = "software_key_not_allowed"
    case snapshotMissing = "snapshot_missing"
    case snapshotUndecodable = "snapshot_undecodable"
    case snapshotSchemaUnsupported = "snapshot_schema_unsupported"
    case sealNotExpected = "seal_not_expected"
    case credentialTypeNotExpected = "credential_type_not_expected"
    case policyChainInvalid = "policy_chain_invalid"
    case journalInvalid = "journal_invalid"
    case statusListInvalid = "status_list_invalid"
    case credentialsInvalid = "credentials_invalid"
    case custodianKeyMismatch = "custodian_key_mismatch"
    case restoreFailed = "restore_failed"
    case cellStorageMissing = "cell_storage_missing"
    case cellStorageUnavailable = "cell_storage_unavailable"
    case cellRestoreRejected = "cell_restore_rejected"
    case logUndecodable = "log_undecodable"
    case vaultBehindGroupLog = "vault_behind_group_log"
    case vaultUnreachable = "vault_unreachable"

    // Many groups on one node.
    case groupBindingMismatch = "group_binding_mismatch"
    case notRegistered = "not_registered"
    case definitionConflict = "definition_conflict"
    case vaultBindingMismatch = "vault_binding_mismatch"
    case storageMissing = "storage_missing"
    case ledgerUnavailable = "ledger_unavailable"
    case ledgerInvalid = "ledger_invalid"
    case keyStoreNotDurable = "key_store_not_durable"
    case creationClosed = "creation_closed"
    case creationLimit = "creation_limit"
    case displayNameTaken = "display_name_taken"
    case ownerDescriptorLabelDiffers = "owner_descriptor_label_differs"
    case hostAlreadyAttached = "host_already_attached"
    /// The role catalogue the group cell holds does not verify: its
    /// approvals, its policy or its payload.
    case catalogueInvalid = "catalogue_invalid"

    /// Maps what restoring a vault can throw to a fixed code. The associated
    /// values of the errors (a schema string, a credential id) are dropped
    /// here: they come from the stored snapshot. Anything unknown is
    /// `restore_failed`.
    public init(_ error: Error) {
        if let error = error as? OrganizationVaultError {
            self = Self.code(for: error)
        } else if let error = error as? OrganizationVaultSnapshotError {
            self = Self.code(for: error)
        } else if error is OrganizationGenesisError || error is GovernancePolicyChainError {
            self = .policyChainInvalid
        } else if error is Swift.DecodingError {
            self = .snapshotUndecodable
        } else {
            self = .restoreFailed
        }
    }

    private static func code(for error: OrganizationVaultError) -> GroupEntityRefusal {
        switch error {
        case .custodianKeyMismatch:
            return .custodianKeyMismatch
        case .snapshotRefused(let reason):
            return code(for: reason)
        case .amendment:
            return .policyChainInvalid
        case .proposalForOtherOrganization,
             .nonceAlreadyUsed,
             .payloadDoesNotMatchApprovedHash,
             .summaryDoesNotMatchPayload,
             .actionClassMismatch,
             .refused,
             .unknownCredential,
             .credentialAlreadyIssued,
             .credentialNotForThisVault,
             .signingInProgress,
             .stateNotStored,
             .membershipNeedsMembershipAdmit,
             .notAMembershipCredential,
             .approverIsSubject,
             .noMemberRole:
            return .restoreFailed
        }
    }

    private static func code(for error: OrganizationVaultSnapshotError) -> GroupEntityRefusal {
        switch error {
        case .unsupportedSchema:
            return .snapshotSchemaUnsupported
        case .sealNotExpected:
            return .sealNotExpected
        case .credentialTypeNotExpected:
            return .credentialTypeNotExpected
        case .journalBroken,
             .journalEntryNotSignedByCustodian,
             .journalDoesNotStartAtGenesis,
             .journalEntryNotBackedByApprovals:
            return .journalInvalid
        case .amendmentsDoNotMatchJournal:
            return .policyChainInvalid
        case .statusListMissing,
             .statusListNotSignedByCustodian,
             .statusListDoesNotMatchJournal:
            return .statusListInvalid
        case .credentialNotSignedByCustodian,
             .credentialsDoNotMatchJournal,
             .credentialUnderUnknownPolicy,
             .membershipNotBackedByApprovals:
            return .credentialsInvalid
        }
    }
}

/// Schemas both cells' Explore contracts use.
enum GroupEntitySchema {
    /// An object value, filled in by `body`.
    static func object(_ body: (inout Object) -> Void) -> Object {
        var object = Object()
        body(&object)
        return object
    }

    /// A field that is always present and may hold nothing: the stated type,
    /// or null.
    static func nullable(_ type: String, description: String? = nil) -> ValueType {
        ExploreContract.oneOfSchema(
            options: [ExploreContract.schema(type: type), ExploreContract.schema(type: "null")],
            description: description
        )
    }
}
