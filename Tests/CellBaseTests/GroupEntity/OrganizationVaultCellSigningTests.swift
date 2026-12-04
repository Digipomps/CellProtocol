// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
import CellBaseTestSupport
@_spi(Testing) @testable import CellBase

// The vault cell builds proposals from its own state, signs only what the
// owners' approvals bind the organization to, tells the node of a revocation
// before the caller hears of it, and signs nothing more after a change it
// could not store.

final class OrganizationVaultCellSigningTests: GroupVaultCellTestCase {
    private struct Group {
        var parties: Parties
        var definition: GroupDefinition
        var cell: OrganizationVaultCell
        var owner: Identity
        var founder: Identity
    }

    /// A group that exists: one founder unless more are named.
    private func makeGroup(founderNames: [String] = ["kjetil"]) async throws -> Group {
        let parties = try await makeParties(founderNames: founderNames)
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        return Group(
            parties: parties,
            definition: definition,
            cell: cell,
            owner: parties.cellOwner,
            founder: try XCTUnwrap(parties.founders.first)
        )
    }

    private func journalCount(_ group: Group) async throws -> ValueType? {
        try await vaultState(group.cell, as: group.owner)[Field.journalCount]
    }

    // MARK: propose

    func testProposeBuildsProposalAndPayloadFromTheVaultAndSignsNothing() async throws {
        let group = try await makeGroup()
        let (cell, owner, founder) = (group.cell, group.owner, group.founder)
        let student = try await identity("student:ada")
        let storedBefore = try XCTUnwrap(cell.persistedSnapshotData)

        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)

        // The proposal is the vault's: this organization, the policy in
        // force, the proposer that was named, and a summary the vault derived
        // from the payload.
        XCTAssertEqual(proposed.proposal.organizationAnchorID, group.definition.anchor.id)
        XCTAssertEqual(proposed.proposal.actionClass, OrganizationActionClass.roleIssue)
        XCTAssertEqual(proposed.proposal.policyHash, try group.definition.initialPolicy().policyHash())
        XCTAssertEqual(proposed.proposal.proposer, try descriptor(founder))
        XCTAssertEqual(proposed.summary, proposed.proposal.payloadSummary)
        XCTAssertEqual(proposed.proposal.createdAt, "2026-12-02T12:00:00Z")
        XCTAssertTrue(proposed.summary.contains(TestRole.student))

        // The payload bytes are what the proposal's hash is a hash of, also
        // after they have crossed the cell boundary and been decoded again.
        let credential = try JSONDecoder().decode(VCClaim.self, from: proposed.payloadJSON)
        XCTAssertEqual(try OrganizationRoleCredential.payloadHash(of: credential), proposed.proposal.payloadHash)
        XCTAssertEqual(credential.credentialSubject[OrganizationRoleCredential.Field.role], .string(TestRole.student))
        XCTAssertEqual(credential.credentialSubject[OrganizationRoleCredential.Field.cohort], .string("2026"))
        XCTAssertTrue(credential.type.contains(group.definition.credentialType))

        // Nothing was signed and nothing was stored.
        let count = try await journalCount(group)
        XCTAssertEqual(count, .integer(1))
        XCTAssertEqual(cell.persistedSnapshotData, storedBefore)
        do {
            let storedData = try await storedSnapshotData(uuid: cell.uuid)
            XCTAssertEqual(storedData, storedBefore)
        }

        // Owner proof only. A founder is an owner of the group and still does
        // not reach the vault cell directly.
        let basePayload = try rolePayload(subject: student, proposer: founder)
        await assertDenied("propose by a founder") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: .object(basePayload), requester: founder)
        }

        // Payloads the cell cannot build a proposal from.
        func refused(_ payload: Object, _ code: String, line: UInt = #line) async {
            await assertVaultError(.invalidPayload(code), code, line: line) {
                try await cell.set(keypath: OrganizationVaultCellContract.propose, value: .object(payload), requester: owner)
            }
        }
        await refused([:], "kind_missing")
        var payload = basePayload
        payload[Action.kind] = .string("payment.send")
        await refused(payload, "kind_unsupported")
        payload = basePayload
        payload[Action.proposer] = nil
        await refused(payload, "proposer_missing")
        payload = basePayload
        payload[Action.proposer] = .data(Data("{".utf8))
        await refused(payload, "proposer_undecodable")
        payload = basePayload
        payload[Action.subject] = .string(student.uuid)
        await refused(payload, "subject_missing")
        payload = basePayload
        payload[Action.role] = .string("  ")
        await refused(payload, "role_missing")
        payload = basePayload
        payload[Action.validUntil] = .string("neste sommer")
        await refused(payload, "validUntil_invalid")
        payload = basePayload
        payload[Action.cohort] = .integer(2026)
        await refused(payload, "cohort_invalid")
        await refused(try revocationPayload(credentialIDs: [], proposer: founder), "credentialIDs_missing")
        payload = try amendmentPayload(next: try group.definition.initialPolicy(), proposer: founder)
        payload[Action.policyJSON] = .data(Data("[]".utf8))
        await refused(payload, "policyJSON_undecodable")

        // A credential the vault never issued cannot be proposed revoked.
        let unknown = try revocationPayload(credentialIDs: ["urn:uuid:ukjent"], proposer: founder)
        await assertVaultRefuses(.unknownCredential("urn:uuid:ukjent"), "revocation of an unknown credential") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: .object(unknown), requester: owner)
        }
        let after = try await journalCount(group)
        XCTAssertEqual(after, .integer(1))
    }

    // MARK: sign, ledger and the status mirror

    func testApprovedBundlesIssueRevokeAndAmendAndTheLedgerShowsEachSignature() async throws {
        let group = try await makeGroup()
        let (cell, owner, founder) = (group.cell, group.owner, group.founder)
        let student = try await identity("student:ada")
        let issuerDID = try IdentityLinkProtocolService.did(for: group.definition.custodianKey)

        // Role: proposed, approved by the one owner, signed by the group key.
        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)
        let bundle = try await bundleJSON(proposed.proposal, approvedBy: [founder])
        let issued = try await sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(issued.journalSequence, 2)
        let credential = try JSONDecoder().decode(VCClaim.self, from: issued.resultJSON)
        let verified = try await credential.verify()
        XCTAssertTrue(verified, "the credential verifies under the custodian key after crossing the cell boundary")
        XCTAssertEqual(credential.proof.verificationMethod, group.definition.custodianKey.uuid)

        var ledger = try await vaultLedger(cell, as: owner)
        guard case .list(let credentials)? = ledger[OrganizationVaultCell.LedgerField.credentials],
              case .object(let row)? = credentials.first,
              case .data(let ledgerCredentialJSON)? = row[OrganizationVaultCell.LedgerField.credentialJSON] else {
            return XCTFail("the ledger has no credential: \(ledger)")
        }
        XCTAssertEqual(credentials.count, 1)
        XCTAssertEqual(row[OrganizationVaultCell.LedgerField.id], .string(credential.id))
        XCTAssertEqual(row[OrganizationVaultCell.LedgerField.revoked], .bool(false))
        XCTAssertEqual(ledgerCredentialJSON, issued.resultJSON, "the ledger hands out the signed bytes")
        guard case .list(let journal)? = ledger[OrganizationVaultCell.LedgerField.journal],
              case .object(let entry)? = journal.last else {
            return XCTFail("the ledger has no journal: \(ledger)")
        }
        XCTAssertEqual(journal.count, 2)
        XCTAssertEqual(entry["sequence"], .integer(2))
        XCTAssertEqual(entry["actionClass"], .string(OrganizationActionClass.roleIssue))
        XCTAssertEqual(entry["proposalHash"], .string(try proposed.proposal.proposalHash().base64EncodedString()))
        XCTAssertEqual(entry["payloadSummary"], .string(proposed.summary))
        XCTAssertEqual(entry["approverUUIDs"], .list([.string(founder.uuid)]))
        guard case .data(let policyJSON)? = ledger[OrganizationVaultCell.LedgerField.policyJSON] else {
            return XCTFail("the ledger has no policy")
        }
        XCTAssertEqual(try JSONDecoder().decode(GovernancePolicy.self, from: policyJSON), try group.definition.initialPolicy())
        guard case .list(let members)? = ledger[OrganizationVaultCell.LedgerField.members],
              case .object(let member)? = members.first else {
            return XCTFail("the ledger has no members")
        }
        XCTAssertEqual(member["uuid"], .string(founder.uuid))
        XCTAssertEqual(member["roles"], .list([.string(TestRole.owner.rawValue)]))

        // The same bundle a second time is refused: the nonce is used.
        await assertVaultRefuses(.nonceAlreadyUsed, "replayed bundle") {
            try await self.sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        }

        // Revocation: the node's mirror answers `revoked` straight after the
        // signature, with no heartbeat in between (the interval is 300 s).
        var status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credential.id)
        XCTAssertEqual(status, .valid)
        let revocation = try await propose(
            try revocationPayload(credentialIDs: [credential.id], proposer: founder), in: cell, as: owner
        )
        let revokeBundle = try await bundleJSON(revocation.proposal, approvedBy: [founder])
        let revoked = try await sign(bundleJSON: revokeBundle, payloadJSON: revocation.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(revoked.journalSequence, 3)
        let list = try JSONDecoder().decode(OrganizationRoleStatusList.self, from: revoked.resultJSON)
        XCTAssertEqual(list.sequence, 2)
        XCTAssertTrue(list.signatureIsValid())
        status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credential.id)
        XCTAssertEqual(status, .revoked)

        ledger = try await vaultLedger(cell, as: owner)
        XCTAssertEqual(ledger[OrganizationVaultCell.LedgerField.statusSequence], .integer(2))
        XCTAssertEqual(ledger[OrganizationVaultCell.LedgerField.revokedCredentialIDs], .list([.string(credential.id)]))
        guard case .list(let afterRevoke)? = ledger[OrganizationVaultCell.LedgerField.credentials],
              case .object(let revokedRow)? = afterRevoke.first else {
            return XCTFail("the revoked credential left the ledger")
        }
        XCTAssertEqual(revokedRow[OrganizationVaultCell.LedgerField.revoked], .bool(true))

        // Revoking what is already revoked spends no sequence number.
        let again = try revocationPayload(credentialIDs: [credential.id], proposer: founder)
        await assertVaultError(.invalidPayload("nothing_to_revoke"), "second revocation of the same credential") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: .object(again), requester: owner)
        }

        // Amendment: a second owner joins. Under roles-one-governance-all the
        // one owner there is approves alone.
        let petter = try await identity("founder:petter")
        let current = try group.definition.initialPolicy()
        let next = try GovernancePolicy.ownerGroup(
            policyID: current.policyID,
            version: current.version + 1,
            previousPolicyHash: try current.policyHash(),
            owners: current.owners + [try descriptor(petter)],
            agreement: .rolesOneGovernanceAll,
            ownerRoleID: current.ownerRoleID,
            validFrom: "2026-12-02T12:00:00Z"
        )
        let amendment = try await propose(try amendmentPayload(next: next, proposer: founder), in: cell, as: owner)
        XCTAssertEqual(amendment.proposal.actionClass, OrganizationActionClass.policyAmend)
        let amendBundle = try await bundleJSON(amendment.proposal, approvedBy: [founder])
        let amended = try await sign(bundleJSON: amendBundle, payloadJSON: amendment.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(amended.journalSequence, 4)
        XCTAssertEqual(try JSONDecoder().decode(GovernancePolicy.self, from: amended.resultJSON), next)
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.policyVersion], .integer(2))
        XCTAssertEqual(state[Field.policyHash], .string(try next.policyHash().base64EncodedString()))
        XCTAssertEqual(state[Field.journalCount], .integer(4))
        XCTAssertEqual(state[Field.issuedCount], .integer(1))
        XCTAssertEqual(state[Field.statusSequence], .integer(2))

        // Storage holds all of it, and a restart adopts it.
        let storedAll = try await storedSnapshot(of: cell)
        XCTAssertEqual(storedAll.journal.count, 4)
        let restarted = try await restartVault(group.definition)
        let restartedState = try await vaultState(restarted, as: owner)
        XCTAssertEqual(restartedState[Field.phase], .string("ready"))
        XCTAssertEqual(restartedState[Field.journalCount], .integer(4))
        XCTAssertEqual(restartedState[Field.policyVersion], .integer(2))
        await assertVaultRefuses(.nonceAlreadyUsed, "bundle replayed after a restart") {
            try await self.sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: restarted, as: owner)
        }
    }

    func testLedgerIsRefusedUnlessTheVaultIsReadyAndToEveryoneButTheCellOwner() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        let cell = try await startFresh(definition)

        await assertVaultError(.notReady(nil), "ledger before the group exists") {
            try await cell.get(keypath: OrganizationVaultCellContract.ledger, requester: owner)
        }
        await assertDenied("ledger read by a founder") {
            try await cell.get(keypath: OrganizationVaultCellContract.ledger, requester: founder)
        }
        clock.now = FixtureGroup.afterGenesis
        await assertVaultError(.notReady(.snapshotMissing), "ledger of a refused vault") {
            try await cell.get(keypath: OrganizationVaultCellContract.ledger, requester: owner)
        }
        let basePayload = try rolePayload(subject: founder, proposer: founder)
        await assertVaultError(.notReady(.snapshotMissing), "propose in a refused vault") {
            try await cell.set(keypath: OrganizationVaultCellContract.propose, value: .object(basePayload), requester: owner)
        }
        await assertVaultError(.notReady(.snapshotMissing), "sign in a refused vault") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.sign,
                value: self.signPayload(bundleJSON: Data(), payloadJSON: Data()),
                requester: owner
            )
        }
    }

    /// FORMAALSSPEC «hvelvet signerer bare det eierne godkjente», at the cell,
    /// through the `{bundleJSON, payloadJSON}` decode.
    func testSignRefusesMissingBundleForeignApproverChangedPayloadAndSummaryMismatch() async throws {
        let group = try await makeGroup(founderNames: ["kjetil", "petter"])
        let (cell, owner, founder) = (group.cell, group.owner, group.founder)
        let student = try await identity("student:ada")
        let stranger = try await identity("stranger")
        let storedBefore = try XCTUnwrap(cell.persistedSnapshotData)
        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)
        let good = try await bundleJSON(proposed.proposal, approvedBy: [founder])

        func refusedPayload(_ payload: ValueType, _ code: String, line: UInt = #line) async {
            await assertVaultError(.invalidPayload(code), code, line: line) {
                try await cell.set(keypath: OrganizationVaultCellContract.sign, value: payload, requester: owner)
            }
        }
        func refusedByVault(
            _ bundle: Data, _ payloadJSON: Data, _ expected: OrganizationVaultError, _ what: String, line: UInt = #line
        ) async {
            await assertVaultRefuses(expected, what, line: line) {
                try await self.sign(bundleJSON: bundle, payloadJSON: payloadJSON, in: cell, as: owner)
            }
        }

        // Owner proof only.
        await assertDenied("sign by a founder") {
            try await cell.set(
                keypath: OrganizationVaultCellContract.sign,
                value: self.signPayload(bundleJSON: good, payloadJSON: proposed.payloadJSON),
                requester: founder
            )
        }

        // No bundle, a bundle that is not bytes, bytes that are not a bundle.
        await refusedPayload(.object([Action.payloadJSON: .data(proposed.payloadJSON)]), "bundleJSON_missing")
        await refusedPayload(
            .object([Action.bundleJSON: .string(good.base64EncodedString()), Action.payloadJSON: .data(proposed.payloadJSON)]),
            "bundleJSON_missing"
        )
        await refusedPayload(.object([Action.bundleJSON: .data(good)]), "payloadJSON_missing")
        await refusedPayload(signPayload(bundleJSON: Data("{}".utf8), payloadJSON: proposed.payloadJSON), "bundleJSON_undecodable")
        await refusedPayload(signPayload(bundleJSON: good, payloadJSON: Data("{".utf8)), "payloadJSON_undecodable")

        // The proposal alone, with no approval, binds nobody.
        let unapproved = try await bundleJSON(proposed.proposal, approvedBy: [])
        await refusedByVault(unapproved, proposed.payloadJSON,
                             .refused(.clauseNotSatisfied(ruleID: OwnershipAgreement.rolesRuleID)), "bundle without approvals")

        // An approval by someone who is not an owner, validly signed.
        let foreign = try await bundleJSON(proposed.proposal, approvedBy: [stranger])
        await refusedByVault(foreign, proposed.payloadJSON,
                             .refused(.approverNotMember(approver: stranger.uuid)), "foreign approver")

        // An owner's approval whose signature is someone else's.
        var forgedApproval = try await OrganizationApproval.signed(
            proposal: proposed.proposal, approver: founder, role: TestRole.owner, now: clock.now
        )
        let strangerSignature = try await stranger.sign(data: try forgedApproval.canonicalPayloadData())
        forgedApproval.signature = try XCTUnwrap(strangerSignature)
        let forged = try JSONEncoder().encode(ApprovalBundle(proposal: proposed.proposal, approvals: [forgedApproval]))
        await refusedByVault(forged, proposed.payloadJSON,
                             .refused(.approvalSignatureInvalid(approver: founder.uuid)), "forged approval signature")

        // An owner who rejected.
        let rejected = try await bundleJSON(proposed.proposal, approvedBy: [founder], decision: .reject)
        await refusedByVault(rejected, proposed.payloadJSON, .refused(.rejected(by: founder.uuid)), "rejected proposal")

        // The approved proposal with another payload: a role for someone else.
        let other = try await propose(try rolePayload(subject: stranger, proposer: founder), in: cell, as: owner)
        await refusedByVault(good, other.payloadJSON, .payloadDoesNotMatchApprovedHash, "changed payload")

        // The approved payload with a longer validity than the owners saw.
        var longer = try JSONDecoder().decode(VCClaim.self, from: proposed.payloadJSON)
        longer.credentialSubject[OrganizationRoleCredential.Field.validUntil] = .string("2036-06-30T00:00:00Z")
        await refusedByVault(good, try JSONEncoder().encode(longer), .payloadDoesNotMatchApprovedHash, "changed validity")

        // A proposal whose summary is not the one the vault derives from the
        // payload, approved by an owner who was shown the wrong text.
        var lying = proposed.proposal
        lying.payloadSummary = "Informasjonssystemer (Ifi, UiO) sender en hilsen."
        let lyingBundle = try await bundleJSON(lying, approvedBy: [founder])
        await refusedByVault(lyingBundle, proposed.payloadJSON, .summaryDoesNotMatchPayload, "summary mismatch")

        // A role approval offered as an amendment.
        var relabelled = proposed.proposal
        relabelled.actionClass = OrganizationActionClass.policyAmend
        let relabelledBundle = try await bundleJSON(relabelled, approvedBy: [founder])
        await refusedPayload(signPayload(bundleJSON: relabelledBundle, payloadJSON: proposed.payloadJSON), "payloadJSON_undecodable")

        // An action class the vault does not sign.
        var unsupported = proposed.proposal
        unsupported.actionClass = "payment.send"
        let unsupportedBundle = try await bundleJSON(unsupported, approvedBy: [founder])
        await refusedPayload(signPayload(bundleJSON: unsupportedBundle, payloadJSON: proposed.payloadJSON), "actionClass_unsupported")

        // A proposal that has expired.
        clock.now = ISO8601DateFormatter().date(from: "2026-12-20T12:00:00Z")!
        await refusedByVault(good, proposed.payloadJSON, .refused(.proposalExpired), "expired proposal")
        clock.now = FixtureGroup.duringGenesis

        // None of it signed or stored anything.
        let count = try await journalCount(group)
        XCTAssertEqual(count, .integer(1))
        XCTAssertEqual(cell.persistedSnapshotData, storedBefore)
        do {
            let storedData = try await storedSnapshotData(uuid: cell.uuid)
            XCTAssertEqual(storedData, storedBefore)
        }
        await assertPhase(cell, .ready)

        // And the good bundle still signs afterwards.
        let signed = try await sign(bundleJSON: good, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(signed.journalSequence, 2)
    }

    /// test.ge.vault-negative, the expired proposal on its own: a bundle the
    /// owners approved in time is refused at the vault one second after the
    /// proposal's `expiresAt`, signs nothing, stores nothing and journals
    /// nothing. Up to and at `expiresAt` the same bytes sign.
    func testAnApprovedProposalIsRefusedAtTheVaultOnceItHasExpired() async throws {
        let group = try await makeGroup()
        let (cell, owner, founder) = (group.cell, group.owner, group.founder)
        let student = try await identity("student:ada")
        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)
        let approved = try await bundleJSON(proposed.proposal, approvedBy: [founder])
        let expiresAt = try XCTUnwrap(ISO8601DateFormatter().date(from: proposed.proposal.expiresAt))
        XCTAssertGreaterThan(expiresAt, clock.now, "the proposal is open when it is made")
        let storedBefore = try XCTUnwrap(cell.persistedSnapshotData)
        let countBefore = try await journalCount(group)

        for late in [1.0, 60, 86_400] {
            clock.now = expiresAt.addingTimeInterval(late)
            await assertVaultRefuses(.refused(.proposalExpired), "\(Int(late)) s after expiresAt") {
                try await self.sign(bundleJSON: approved, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
            }
        }
        let countAfter = try await journalCount(group)
        XCTAssertEqual(countAfter, countBefore, "an expired proposal is not journalled")
        XCTAssertEqual(cell.persistedSnapshotData, storedBefore)
        let storedData = try await storedSnapshotData(uuid: cell.uuid)
        XCTAssertEqual(storedData, storedBefore)
        await assertPhase(cell, .ready)

        // At the instant it expires the proposal is still open, and the
        // refusals above used up nothing: the same bytes sign once.
        clock.now = expiresAt
        let signed = try await sign(bundleJSON: approved, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(signed.journalSequence, 2)
        clock.now = FixtureGroup.duringGenesis
    }

    // MARK: Store failure

    func testStoreFailureStopsSigningAndRebuildsFromLastStoredSnapshot() async throws {
        let group = try await makeGroup()
        let (cell, owner, founder) = (group.cell, group.owner, group.founder)
        let student = try await identity("student:ada")
        let issuerDID = try IdentityLinkProtocolService.did(for: group.definition.custodianKey)
        let storedBefore = try XCTUnwrap(cell.persistedSnapshotData)
        let proposed = try await propose(try rolePayload(subject: student, proposer: founder), in: cell, as: owner)
        let bundle = try await bundleJSON(proposed.proposal, approvedBy: [founder])
        let credentialID = try JSONDecoder().decode(VCClaim.self, from: proposed.payloadJSON).id

        // The disk drops the write. The signature was made and is not handed
        // out, because storage does not hold it.
        front.dropWrites = true
        await assertVaultError(.persistenceUnavailable, "sign with a store that drops the write") {
            try await self.sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        }
        await assertPhase(cell, .storeFailed)
        var state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("storeFailed"))
        XCTAssertEqual(state[Field.refusal], .null)
        XCTAssertEqual(Set(state.keys), Self.refusedFields, "a store-failed state carries four fields")
        XCTAssertEqual(cell.persistedSnapshotData, storedBefore)
        do {
            let storedData = try await storedSnapshotData(uuid: cell.uuid)
            XCTAssertEqual(storedData, storedBefore)
        }

        // The next call starts a new vault from what storage holds. It has
        // no trace of the lost signature.
        var ledger = try await vaultLedger(cell, as: owner)
        await assertPhase(cell, .ready)
        XCTAssertEqual(ledger[OrganizationVaultCell.LedgerField.credentials], .list([]))
        guard case .list(let journal)? = ledger[OrganizationVaultCell.LedgerField.journal] else {
            return XCTFail("no journal")
        }
        XCTAssertEqual(journal.count, 1)

        // While storage still drops writes, signing keeps failing and nothing
        // gets out.
        await assertVaultError(.persistenceUnavailable, "second sign with the store still failing") {
            try await self.sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        }
        await assertPhase(cell, .storeFailed)
        let status = await CredentialStatusRegistry.shared.status(issuerDID: issuerDID, credentialID: credentialID)
        XCTAssertEqual(status, .valid, "the mirror is still the genesis list")
        do {
            let storedData = try await storedSnapshotData(uuid: cell.uuid)
            XCTAssertEqual(storedData, storedBefore)
        }

        // Storage answers again. The same bundle signs: its nonce was never
        // recorded as used, because the state that used it was never stored.
        front.dropWrites = false
        let signed = try await sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(signed.journalSequence, 2)
        await assertPhase(cell, .ready)
        state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.phase], .string("ready"))
        XCTAssertEqual(state[Field.journalCount], .integer(2))
        XCTAssertEqual(state[Field.issuedCount], .integer(1))
        let stored = try await storedSnapshot(of: cell)
        XCTAssertEqual(stored.journal.count, 2)
        XCTAssertEqual(stored.issued.map(\.id), [credentialID])
        ledger = try await vaultLedger(cell, as: owner)
        guard case .list(let credentials)? = ledger[OrganizationVaultCell.LedgerField.credentials] else {
            return XCTFail("no credentials")
        }
        XCTAssertEqual(credentials.count, 1)
    }

    // MARK: Busy

    func testSecondSignWhileBusyIsReportedAsRetry() async throws {
        // The custodian's signatures can be held back, so the test can stand
        // in the middle of the first signing call.
        let holding = try XCTUnwrap(vault)
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)

        let ada = try await identity("student:ada")
        let bo = try await identity("student:bo")
        let first = try await propose(try rolePayload(subject: ada, proposer: founder), in: cell, as: owner)
        let second = try await propose(try rolePayload(subject: bo, proposer: founder), in: cell, as: owner)
        let firstBundle = try await bundleJSON(first.proposal, approvedBy: [founder])
        let secondBundle = try await bundleJSON(second.proposal, approvedBy: [founder])
        let firstPayload = signPayload(bundleJSON: firstBundle, payloadJSON: first.payloadJSON)

        holding.hold(parties.custodian)
        // Whatever happens below, the held signature is let go, so no call
        // is left waiting when the test ends.
        defer { holding.release() }
        let inFlight = Task {
            try await cell.set(keypath: OrganizationVaultCellContract.sign, value: firstPayload, requester: owner)
        }
        try await withTimeout(seconds: 20, "the first sign never reached the custodian") {
            while holding.waitingCount == 0 {
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }

        // The second call is not queued and signs nothing.
        // Under a timeout: a second call that queues behind the first would
        // otherwise wait for a release that comes only after it.
        await assertVaultError(.retry, "second sign while the first is in progress") {
            try await self.withTimeout(seconds: 20, "the second sign waited for the first instead of answering") {
                try await self.sign(bundleJSON: secondBundle, payloadJSON: second.payloadJSON, in: cell, as: owner)
            }
        }
        XCTAssertEqual(OrganizationVaultCellError.retry.reasonCode, "retry")
        // Reads are answered meanwhile, from the state storage holds.
        let during = try await vaultState(cell, as: owner)
        XCTAssertEqual(during[Field.journalCount], .integer(1))

        holding.release()
        let firstResult = try await inFlight.value
        guard case .object(let firstObject)? = firstResult else {
            return XCTFail("the first sign did not finish: \(String(describing: firstResult))")
        }
        XCTAssertEqual(firstObject[Action.journalSequence], .integer(2))

        // Asked again, the second one signs.
        let retried = try await sign(bundleJSON: secondBundle, payloadJSON: second.payloadJSON, in: cell, as: owner)
        XCTAssertEqual(retried.journalSequence, 3)
        let state = try await vaultState(cell, as: owner)
        XCTAssertEqual(state[Field.issuedCount], .integer(2))
    }

    // MARK: Heartbeat

    func testReadyVaultOffersItsStatusListAgainAtEveryHeartbeatAndAStoreFailedOneDoesNot() async throws {
        let parties = try await makeParties()
        let owner = parties.cellOwner
        let founder = try XCTUnwrap(parties.founders.first)
        let definition = try makeDefinition(parties)
        let issuerDID = try IdentityLinkProtocolService.did(for: definition.custodianKey)
        let maximumAge: TimeInterval = 0.4

        @Sendable func mirrorIsFresh() async -> Bool {
            await CredentialStatusRegistry.shared.status(
                issuerDID: issuerDID, credentialID: "any", now: Date(), maximumAge: maximumAge
            ) == .valid
        }

        heartbeat = 0.05
        let cell = try await startFresh(definition)
        try await createGroup(in: cell, definition: definition, parties: parties)
        let proposed = try await propose(try rolePayload(subject: owner, proposer: founder), in: cell, as: owner)
        let bundle = try await bundleJSON(proposed.proposal, approvedBy: [founder])

        // Well past the allowed age since genesis offered the list, the
        // mirror is still fresh: the heartbeat keeps offering it.
        try await Task.sleep(nanoseconds: 900_000_000)
        try await withTimeout(seconds: 20, "the heartbeat never refreshed the mirror") {
            while await mirrorIsFresh() == false {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }

        // A vault whose store failed offers nothing, so the mirror goes
        // stale and role checks close.
        front.dropWrites = true
        await assertVaultError(.persistenceUnavailable, "sign with a store that drops the write") {
            try await self.sign(bundleJSON: bundle, payloadJSON: proposed.payloadJSON, in: cell, as: owner)
        }
        await assertPhase(cell, .storeFailed)
        try await withTimeout(seconds: 20, "the mirror stayed fresh although the vault is not ready") {
            while await mirrorIsFresh() {
                try await Task.sleep(nanoseconds: 50_000_000)
            }
        }
        try await Task.sleep(nanoseconds: 300_000_000)
        let stillStale = await mirrorIsFresh() == false
        XCTAssertTrue(stillStale)
        await assertPhase(cell, .storeFailed)

        // Storage answers, the next call rebuilds the vault, and the same
        // heartbeat offers the list again.
        front.dropWrites = false
        _ = try await vaultLedger(cell, as: owner)
        await assertPhase(cell, .ready)
        try await Task.sleep(nanoseconds: 900_000_000)
        try await withTimeout(seconds: 20, "the heartbeat did not resume after the rebuild") {
            while await mirrorIsFresh() == false {
                try await Task.sleep(nanoseconds: 20_000_000)
            }
        }
    }
}
