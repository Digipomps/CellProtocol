// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  InteropFixturesV1MembershipCases.swift
//  PDD_medlemsbevis-gruppe_2026-11-24, WP4 (test.cred.roundtrip, test.cred.tampered,
//  test.mod.scope-negative, test.access.matrix).
//
//  Golden cases for membership in a group: a policy with a moderator, the two
//  kinds of membership credential (admitted by a moderator, admitted with a
//  Norwegian national-ID eID), a tampered one, the evaluator's decision when a
//  moderator approves a membership and when the same moderator tries to give
//  another role, and a status list that revokes a membership. Python and Go
//  must reach the same verdicts.
//

import Foundation
@testable import CellBase

extension InteropFixturesV1Tests {
    /// A moderator who is not an owner. A public test key like the others.
    static let carol = party("carol", uuid: "6F1C2B0A-0000-4000-8000-00000000CA70")

    static func membershipCases() async throws -> [Case] {
        var cases: [Case] = []
        let flow = "org"

        // Alice owns the group; Carol is moderator and nothing else.
        let moderated = try GovernancePolicy.ownerGroup(
            policyID: orgAnchorID, owners: [alice.descriptor], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: orgValidFrom, moderators: [carol.descriptor])
        cases.append(try record("org.policy.moderated", flow: flow, type: "GovernancePolicy",
            description: "Alice eier gruppa; Carol er moderator. Regelen membership: én moderator, eller eierne etter rolleregelen, kan godta og trekke medlemskap.",
            value: moderated, excluded: [], canonical: try moderated.canonicalPayloadData(),
            signer: nil, signature: nil, verdict: "valid",
            related: ["policyHashBase64": try moderated.policyHash().base64EncodedString()]))

        let issuerDID = try IdentityLinkProtocolService.did(for: custodian.descriptor)
        func membership(_ via: OrganizationRoleCredential.AdmissionRoute, serial: String) throws -> VCClaim {
            var credential = try OrganizationRoleCredential.unsigned(
                organizationAnchorID: orgAnchorID, credentialType: "InteropGruppeRoleCredential",
                custodian: custodian.descriptor, subject: bob.descriptor, role: TestRole.member.rawValue,
                cohort: nil, validUntil: "2027-06-30", policyHash: try moderated.policyHash(),
                issuedAt: rfc3339("2026-10-27T11:59:45Z"), memberRoleID: TestRole.member.rawValue, admittedVia: via)
            credential.id = "cell:///identity/\(bob.uuid)/claims/0201E000-0000-4000-8000-00000000\(serial)"
            credential.proof.created = rfc3339("2026-10-27T11:59:45Z")
            credential.proof.signatureData = try custodian.sign(try unsignedClaimData(credential))
            return credential
        }
        func credentialCase(_ id: String, _ text: String, _ credential: VCClaim) async throws -> Case {
            let verdict = await asyncVerdict { [credential] in try await credential.verify() }
            return try record(id, flow: flow, type: "VCClaim", description: text,
                value: credential, excluded: ["proof"], canonical: try unsignedClaimData(credential),
                signer: custodian.descriptor, signature: credential.proof.signatureData, verdict: verdict,
                related: [
                    "payloadHashBase64": try OrganizationRoleCredential.payloadHash(of: credential).base64EncodedString(),
                    "summary": OrganizationRoleCredential.summary(of: credential, displayName: "Interop-gruppa (test)"),
                    "issuerDID": issuerDID,
                    "holderDID": try IdentityLinkProtocolService.did(for: bob.descriptor),
                    "policy": "org.policy.moderated",
                ])
        }

        let byModerator = try membership(.moderator, serial: "0101")
        cases.append(try await credentialCase("org.membership.moderator",
            "Gruppa godtar Bob som medlem etter en moderators skjønn. role = member, admittedVia = moderator. Ingen pseudonym i beviset.",
            byModerator))
        let byNationalID = try membership(.nationalIDNorway, serial: "0102")
        cases.append(try await credentialCase("org.membership.national-id",
            "Gruppa godtar Bob som medlem etter eID med norsk nummer. admittedVia = national-id:NO. Nummeret og pseudonymet er ikke i beviset.",
            byNationalID))
        var tampered = byModerator
        tampered.credentialSubject[OrganizationRoleCredential.Field.admittedVia] = .string(OrganizationRoleCredential.AdmissionRoute.nationalIDNorway.rawValue)
        cases.append(try await credentialCase("org.membership.tampered",
            "admittedVia er endret fra moderator til national-id:NO etter signering.", tampered))

        // Carol approves the membership as moderator; the same approval for a role is refused.
        func approval(_ proposal: OrganizationActionProposal, by party: Party, role: OrganizationRole) throws -> OrganizationApproval {
            var approval = OrganizationApproval(proposalHash: try proposal.proposalHash(), approver: party.descriptor,
                                                role: role, decision: .approve, approvedAt: orgApprovedAt)
            approval.signature = try party.sign(try approval.canonicalPayloadData())
            return approval
        }
        func bundleCase(_ id: String, _ text: String, _ bundle: ApprovalBundle) throws -> Case {
            try record(id, flow: flow, type: "ApprovalBundle", description: text,
                value: bundle, excluded: [], canonical: try CanonicalPayloadEncoder.data(for: bundle),
                signer: nil, signature: nil, verdict: bundleVerdict(moderated, bundle),
                related: ["policy": "org.policy.moderated"])
        }
        let admit = try orgProposal(under: moderated, actionClass: OrganizationActionClass.membershipAdmit,
            payloadHash: try OrganizationRoleCredential.payloadHash(of: byModerator),
            summary: OrganizationRoleCredential.summary(of: byModerator, displayName: "Interop-gruppa (test)"),
            label: "membership-admit", proposer: bob)
        cases.append(try bundleCase("org.bundle.membership-admit.moderator",
            "Carol godkjenner medlemskapet som moderator; regelen membership holder.",
            ApprovalBundle(proposal: admit, approvals: [try approval(admit, by: carol, role: TestRole.moderator)])))

        var role = try OrganizationRoleCredential.unsigned(
            organizationAnchorID: orgAnchorID, credentialType: "InteropGruppeRoleCredential",
            custodian: custodian.descriptor, subject: bob.descriptor, role: TestRole.researcher,
            cohort: "MasterHAVEN26", validUntil: "2027-06-30", policyHash: try moderated.policyHash(),
            issuedAt: rfc3339("2026-10-27T11:59:45Z"), memberRoleID: TestRole.member.rawValue)
        role.id = "cell:///identity/\(bob.uuid)/claims/0201E000-0000-4000-8000-000000000103"
        let roleIssue = try orgProposal(under: moderated, actionClass: OrganizationActionClass.roleIssue,
            payloadHash: try OrganizationRoleCredential.payloadHash(of: role),
            summary: OrganizationRoleCredential.summary(of: role, displayName: "Interop-gruppa (test)"),
            label: "moderator-role-issue", proposer: carol)
        cases.append(try bundleCase("org.bundle.role-issue.moderator",
            "Carol prøver å gi rollen researcher som moderator. Bare eiere gir roller; avvises.",
            ApprovalBundle(proposal: roleIssue, approvals: [try approval(roleIssue, by: carol, role: TestRole.moderator)])))

        var list = OrganizationRoleStatusList(organizationAnchorID: orgAnchorID, issuerDID: issuerDID, sequence: 2,
            issuedAt: "2026-10-27T11:59:50Z", revokedCredentialIDs: [byNationalID.id])
        list.signature = try custodian.sign(try list.canonicalPayloadData())
        cases.append(try record("org.status.membership-revoked", flow: flow, type: "OrganizationRoleStatusList",
            description: "Moderator har trukket Bobs eID-medlemskap tilbake.",
            value: list, excluded: ["signature"], canonical: try list.canonicalPayloadData(),
            signer: custodian.descriptor, signature: list.signature,
            verdict: list.signatureIsValid() ? "valid" : "bad_signature",
            related: ["issuerDID": issuerDID]))
        return cases
    }
}
