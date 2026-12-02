// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// What the two cells share with their callers (design §3.2, §3.3, §8).
//   fixed refusal codes       testRefusalCodesDropWhatTheErrorsCarry, testRefusalCodesForManyGroupsAreFixed
//   label-relative keys       testContractKeysAreLabelRelative
//   purposes per group        testAcceptedPurposesComeFromTheGroupsOwnPrefix
//   no group in the contract  testContractNamesNoGroup
final class GroupEntityContractTests: XCTestCase {

    func testRefusalCodesDropWhatTheErrorsCarry() {
        let hostile = "<script>alert(1)</script>"
        let cases: [(Error, GroupEntityRefusal)] = [
            (OrganizationVaultError.custodianKeyMismatch, .custodianKeyMismatch),
            (OrganizationVaultError.snapshotRefused(.unsupportedSchema(hostile)), .snapshotSchemaUnsupported),
            (OrganizationVaultError.snapshotRefused(.sealNotExpected), .sealNotExpected),
            (OrganizationVaultError.snapshotRefused(.credentialTypeNotExpected(hostile)), .credentialTypeNotExpected),
            (OrganizationVaultError.snapshotRefused(.journalBroken), .journalInvalid),
            (OrganizationVaultError.snapshotRefused(.journalEntryNotSignedByCustodian(sequence: 2)), .journalInvalid),
            (OrganizationVaultError.snapshotRefused(.journalDoesNotStartAtGenesis), .journalInvalid),
            (OrganizationVaultError.snapshotRefused(.journalEntryNotBackedByApprovals(sequence: 2)), .journalInvalid),
            (OrganizationVaultError.snapshotRefused(.amendmentsDoNotMatchJournal), .policyChainInvalid),
            (OrganizationVaultError.snapshotRefused(.statusListMissing), .statusListInvalid),
            (OrganizationVaultError.snapshotRefused(.statusListNotSignedByCustodian), .statusListInvalid),
            (OrganizationVaultError.snapshotRefused(.statusListDoesNotMatchJournal), .statusListInvalid),
            (OrganizationVaultError.snapshotRefused(.credentialNotSignedByCustodian(hostile)), .credentialsInvalid),
            (OrganizationVaultError.snapshotRefused(.credentialsDoNotMatchJournal), .credentialsInvalid),
            (OrganizationVaultError.snapshotRefused(.credentialUnderUnknownPolicy(hostile)), .credentialsInvalid),
            (OrganizationVaultError.amendment(.previousHashMismatch), .policyChainInvalid),
            (OrganizationVaultSnapshotError.sealNotExpected, .sealNotExpected),
            (OrganizationGenesisError.founderSignatureMissing(hostile), .policyChainInvalid),
            (OrganizationGenesisError.policyHashMismatch, .policyChainInvalid),
            (GovernancePolicyChainError.policyIDChanged, .policyChainInvalid),
            (OrganizationVaultError.unknownCredential(hostile), .restoreFailed),
            (OrganizationVaultError.stateNotStored, .restoreFailed),
            (CocoaError(.fileReadCorruptFile), .restoreFailed),
        ]
        for (error, expected) in cases {
            let refusal = GroupEntityRefusal(error)
            XCTAssertEqual(refusal, expected, "\(error)")
            XCTAssertFalse(refusal.rawValue.contains(hostile))
        }
        let undecodable = Swift.DecodingError.dataCorrupted(
            Swift.DecodingError.Context(codingPath: [], debugDescription: hostile))
        XCTAssertEqual(GroupEntityRefusal(undecodable), .snapshotUndecodable)

        // Codes are fixed lower-case words: nothing can be put into one.
        for code in GroupEntityRefusal.allCases {
            XCTAssertNotNil(code.rawValue.range(of: "^[a-z_]+$", options: .regularExpression), code.rawValue)
        }
        XCTAssertEqual(Set(GroupEntityRefusal.allCases.map(\.rawValue)).count, GroupEntityRefusal.allCases.count)
        // 23 from the two-cell design, 13 for many groups on one node and
        // one for the role catalogue the owners decide.
        XCTAssertEqual(GroupEntityRefusal.allCases.count, 37)
        XCTAssertEqual(GroupEntityRefusal.catalogueInvalid.rawValue, "catalogue_invalid")
    }

    /// Design §3.3: each new code is a fixed string and carries nothing from
    /// storage. No error maps to one of them: they are set by the host and
    /// the cells from their own checks.
    func testRefusalCodesForManyGroupsAreFixed() throws {
        let expected: [(GroupEntityRefusal, String)] = [
            (.groupBindingMismatch, "group_binding_mismatch"),
            (.notRegistered, "not_registered"),
            (.definitionConflict, "definition_conflict"),
            (.vaultBindingMismatch, "vault_binding_mismatch"),
            (.storageMissing, "storage_missing"),
            (.ledgerUnavailable, "ledger_unavailable"),
            (.ledgerInvalid, "ledger_invalid"),
            (.keyStoreNotDurable, "key_store_not_durable"),
            (.creationClosed, "creation_closed"),
            (.creationLimit, "creation_limit"),
            (.displayNameTaken, "display_name_taken"),
            (.ownerDescriptorLabelDiffers, "owner_descriptor_label_differs"),
            (.hostAlreadyAttached, "host_already_attached"),
        ]
        XCTAssertEqual(expected.count, 13)
        for (code, raw) in expected {
            XCTAssertEqual(code.rawValue, raw)
            XCTAssertEqual(GroupEntityRefusal(rawValue: raw), code)
            // On the wire a refusal is its code and nothing else.
            XCTAssertEqual(String(decoding: try JSONEncoder().encode([code]), as: UTF8.self), "[\"\(raw)\"]")
        }
        // The codes the cells answered with before the move are unchanged.
        for raw in ["deployment_missing", "cell_owner_not_expected", "software_key_not_allowed", "seal_not_expected",
                    "cell_storage_missing", "cell_storage_unavailable", "vault_behind_group_log", "vault_unreachable"] {
            XCTAssertNotNil(GroupEntityRefusal(rawValue: raw), raw)
        }
        XCTAssertNil(GroupEntityRefusal(rawValue: "group_binding_mismatch: entity:x"))
        XCTAssertEqual(GroupDefinitionConflict.displayName.rawValue, GroupEntityRefusal.displayNameTaken.rawValue)
    }

    func testContractKeysAreLabelRelative() {
        XCTAssertEqual(GroupEntityContract.label, "group")
        XCTAssertEqual(OrganizationVaultCellContract.label, "vault")

        // No key repeats the label: the surface path is label + "." + key.
        let groupKeys = GroupEntityContract.openKeys + GroupEntityContract.readKeys + GroupEntityContract.writeKeys
        XCTAssertEqual(Set(groupKeys).count, groupKeys.count)
        // The 20 keys the cells had before the move, the nonce key, the
        // holder's own credentials, the catalogue proposal and the signed
        // status list.
        XCTAssertEqual(groupKeys.count, 24)
        for key in groupKeys {
            XCTAssertFalse(key.hasPrefix(GroupEntityContract.label + "."), key)
        }
        XCTAssertEqual(
            GroupEntityContract.openKeys, ["admission.admitted", "identity.describe", "credentials.mine", "status.list"])
        XCTAssertTrue(GroupEntityContract.writeKeys.contains("catalogue.propose"))
        XCTAssertEqual(GroupEntityContract.readKeys, ["state", "log", "genesis.seal"])
        XCTAssertTrue(GroupEntityContract.writeKeys.contains("proposal.approve"))
        XCTAssertTrue(GroupEntityContract.writeKeys.contains("proposal.reject"))
        // The nonce is asked for through a key only an admitted owner has.
        XCTAssertEqual(GroupEntityContract.proposalChallenge, "proposal.challenge")
        XCTAssertTrue(GroupEntityContract.writeKeys.contains(GroupEntityContract.proposalChallenge))
        XCTAssertFalse(GroupEntityContract.openKeys.contains(GroupEntityContract.proposalChallenge))
        XCTAssertFalse(GroupEntityContract.readKeys.contains(GroupEntityContract.proposalChallenge))

        // Stop and resume are the node owner's and sit on the vault cell.
        XCTAssertFalse(groupKeys.contains { $0.hasPrefix("operate.") })
        XCTAssertEqual(OrganizationVaultCellContract.operateStop, "operate.stop")
        XCTAssertEqual(OrganizationVaultCellContract.operatorKeys, ["operate.state", "operate.stop", "operate.resume"])
        XCTAssertEqual(OrganizationVaultCellContract.ownerOnlyMutations, ["genesis", "propose", "sign"])
        XCTAssertEqual(OrganizationVaultCellContract.ownerOnlyReads, ["state", "ledger"])
        // The operator template reads no owner data and signs nothing.
        let ownerOnly = OrganizationVaultCellContract.ownerOnlyReads.union(OrganizationVaultCellContract.ownerOnlyMutations)
        XCTAssertTrue(ownerOnly.isDisjoint(with: OrganizationVaultCellContract.operatorKeys))
    }

    func testAcceptedPurposesComeFromTheGroupsOwnPrefix() {
        let prefix = FixtureGroup.purposePrefix
        let accepted = GroupEntityContract.acceptedPurposes(prefix: prefix)
        XCTAssertEqual(accepted.count, 10)
        for name in ["owns-cells", "vault", "genesis", "owners", "roles", "revoke", "approve",
                     "owner-surface", "ownership-agreement", "owner-onboarding"] {
            XCTAssertTrue(accepted.contains("purpose://candidate.informasjonssystemer-gruppeentitet." + name), name)
        }
        XCTAssertFalse(accepted.contains(GroupEntityContract.unknownPurpose))

        // Another group's purposes are not this group's.
        let other = GroupEntityContract.acceptedPurposes(prefix: "purpose://test.another-group.")
        XCTAssertEqual(other.count, 10)
        XCTAssertTrue(other.contains("purpose://test.another-group.roles"))
        XCTAssertTrue(accepted.isDisjoint(with: other))
    }

    /// The constants that named one group are gone: an endpoint is built from
    /// the group's own names and the identity contexts from its anchor.
    func testContractNamesNoGroup() throws {
        let names = FixtureGroup.names
        XCTAssertEqual(names.groupEndpoint, "cell:///" + names.group)
        XCTAssertEqual(names.vaultEndpoint, "cell:///" + names.vault)
        XCTAssertNotEqual(FixtureGroup.anchor.ownerContext, FixtureGroup.anchor.custodianContext)

        let other = GroupNames(derivedFrom: try GroupAnchor(slug: "another-group"))
        XCTAssertNotEqual(other.groupEndpoint, names.groupEndpoint)
        XCTAssertNotEqual(other.vaultEndpoint, names.vaultEndpoint)

        // A nullable field's schema says: the stated type, or null.
        guard case .object(let schema) = GroupEntitySchema.nullable("string", description: "A fixed code, or null.") else {
            return XCTFail("a schema is an object")
        }
        guard case .list(let options)? = schema[ExploreContract.Field.oneOf] else {
            return XCTFail("a nullable schema lists its two forms")
        }
        XCTAssertEqual(options.count, 2)
        XCTAssertEqual(options, [ExploreContract.schema(type: "string"), ExploreContract.schema(type: "null")])
    }
}
