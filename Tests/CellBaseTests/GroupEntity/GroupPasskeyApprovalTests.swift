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
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

// Decisions through the group cell with a passkey verifier that checks what
// a host's verifier checks, not the stub: an owner's approval or rejection
// counts only with an assertion from that owner's own passkey for exactly
// the challenge the cell issued for that proposal, decision and owner.
// CellBase has no WebAuthn. The passkey here is a test key in the test
// vault, and the assertion is a signature over test authenticator data and
// client data, so every check a WebAuthn verifier makes has a stand-in.

/// A passkey: a key of its own, apart from the owner's identity key, and a
/// credential id.
struct TestPasskey {
    let key: Identity
    let credentialID: Data

    /// What the authenticator signs, and what it signs with.
    struct Assertion {
        var credentialID: Data
        var authenticatorData: Data
        var clientDataJSON: Data
        var signature: Data

        func evidence(challenge: Data, performedAt: Date) -> IdentityLinkFreshAuthEvidence {
            IdentityLinkFreshAuthEvidence(
                method: TestPasskeyVerifier.method,
                challenge: challenge,
                performedAt: IdentityLinkProtocolService.iso8601(performedAt),
                credentialID: credentialID,
                authenticatorData: authenticatorData,
                clientDataJSON: clientDataJSON,
                signature: signature
            )
        }
    }

    static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// An assertion over `challenge`. `counts` false is a synced passkey,
    /// whose counter stays at zero.
    func assertion(
        challenge: Data,
        counts: Bool = true,
        signCount: Int? = nil,
        origin: String = TestPasskeyVerifier.origin,
        relyingPartyID: String = TestPasskeyVerifier.relyingPartyID,
        userVerified: Bool = true,
        store: TestPasskeyVerifier
    ) async throws -> Assertion {
        let count = signCount ?? (counts ? store.signCount(of: self) + 1 : 0)
        let authenticatorData = try JSONSerialization.data(
            withJSONObject: ["rpId": relyingPartyID, "uv": userVerified, "signCount": count], options: [.sortedKeys])
        let clientDataJSON = try JSONSerialization.data(
            withJSONObject: ["type": "webauthn.get", "challenge": Self.base64URL(challenge), "origin": origin],
            options: [.sortedKeys, .withoutEscapingSlashes])
        let signed = try await key.sign(data: authenticatorData + clientDataJSON)
        let signature = try XCTUnwrap(signed)
        return Assertion(
            credentialID: credentialID, authenticatorData: authenticatorData,
            clientDataJSON: clientDataJSON, signature: signature)
    }
}

/// A host's passkey verifier as a test sees it: a table of enrolled
/// passkeys with their owners and counters, the checks a WebAuthn verifier
/// makes, and what it was asked.
final class TestPasskeyVerifier: GroupApprovalFreshAuthVerifying, @unchecked Sendable {
    static let method = "passkey"
    static let relyingPartyID = "group.example.test"
    static let origin = "https://group.example.test"

    private struct Enrolled {
        var ownerUUID: String
        var key: Identity
        var signCount: Int
    }

    private let lock = NSLock()
    private var table: [Data: Enrolled] = [:]
    private var looked: [Data] = []
    private var used: Set<Data> = []
    private var failing = false

    func enroll(_ passkey: TestPasskey, for ownerUUID: String, signCount: Int = 0) {
        lock.lock()
        defer { lock.unlock() }
        table[passkey.credentialID] = Enrolled(ownerUUID: ownerUUID, key: passkey.key, signCount: signCount)
    }

    func signCount(of passkey: TestPasskey) -> Int {
        lock.lock()
        defer { lock.unlock() }
        return table[passkey.credentialID]?.signCount ?? 0
    }

    /// The credential ids looked up, in order.
    var lookups: [Data] {
        lock.lock()
        defer { lock.unlock() }
        return looked
    }

    /// True makes the table not answer, as a database that is down.
    var failsLookups: Bool {
        get {
            lock.lock()
            defer { lock.unlock() }
            return failing
        }
        set {
            lock.lock()
            defer { lock.unlock() }
            failing = newValue
        }
    }

    func verify(
        evidence: IdentityLinkFreshAuthEvidence,
        expectedChallenge: Data,
        approver: IdentityPublicKeyDescriptor,
        now: Date
    ) async -> Bool {
        guard evidence.method == Self.method,
              let credentialID = evidence.credentialID,
              let authenticatorData = evidence.authenticatorData,
              let clientDataJSON = evidence.clientDataJSON,
              let signature = evidence.signature,
              let clientData = try? JSONSerialization.jsonObject(with: clientDataJSON) as? [String: Any],
              clientData["type"] as? String == "webauthn.get",
              clientData["challenge"] as? String == TestPasskey.base64URL(expectedChallenge),
              clientData["origin"] as? String == Self.origin,
              let authenticator = try? JSONSerialization.jsonObject(with: authenticatorData) as? [String: Any],
              authenticator["rpId"] as? String == Self.relyingPartyID,
              authenticator["uv"] as? Bool == true,
              let count = authenticator["signCount"] as? Int else {
            return false
        }
        lock.lock()
        looked.append(credentialID)
        let enrolled = failing ? nil : table[credentialID]
        lock.unlock()
        guard let enrolled, enrolled.ownerUUID == approver.uuid,
              IdentityPublicKeySignatureVerifier.verify(
                signature: signature, messageData: authenticatorData + clientDataJSON, identity: enrolled.key) else {
            return false
        }
        lock.lock()
        defer { lock.unlock() }
        // An assertion is used once, also from a passkey that does not count.
        guard used.insert(signature).inserted else { return false }
        if count != 0 || enrolled.signCount != 0 {
            guard count > enrolled.signCount else { return false }
            table[credentialID]?.signCount = count
        }
        return true
    }
}

final class GroupPasskeyApprovalTests: GroupEntityCellTestCase {
    private struct PasskeyStage {
        var stage: GroupStage
        var store: TestPasskeyVerifier
        var passkeys: [String: TestPasskey]

        var group: GroupEntityCell { stage.group }

        func passkey(_ owner: Identity) throws -> TestPasskey {
            try XCTUnwrap(passkeys[owner.uuid])
        }
    }

    private func makePasskey(_ name: String) async throws -> TestPasskey {
        var credentialID = Data(count: 16)
        for index in credentialID.indices {
            credentialID[index] = UInt8.random(in: UInt8.min...UInt8.max)
        }
        return TestPasskey(key: try await identity("passkey:\(name)"), credentialID: credentialID)
    }

    /// The group with the passkey verifier as the host's, and one passkey
    /// enrolled for each founder.
    private func makePasskeyStage(founderNames: [String] = ["kjetil"]) async throws -> PasskeyStage {
        let store = TestPasskeyVerifier()
        freshAuthVerifier = store
        let stage = try await makeGroupStage(founderNames: founderNames, verifier: false)
        var passkeys: [String: TestPasskey] = [:]
        for (founder, name) in zip(stage.founders, founderNames) {
            let passkey = try await makePasskey(name)
            store.enroll(passkey, for: founder.uuid)
            passkeys[founder.uuid] = passkey
        }
        return PasskeyStage(stage: stage, store: store, passkeys: passkeys)
    }

    /// The challenge the cell issues for this proposal, decision and
    /// approver: a new nonce each time it is asked.
    private func prompt(
        _ created: CreatedProposal,
        _ decision: OrganizationApprovalDecision,
        _ approver: Identity,
        in group: GroupEntityCell
    ) async throws -> Data {
        try await challenge(created.proposalID, decision, as: approver, in: group).challenge
    }

    /// The approver's signed decision carrying `evidence`, sent to the key
    /// that stands for the decision.
    private func send(
        _ created: CreatedProposal,
        in group: GroupEntityCell,
        as approver: Identity,
        _ decision: OrganizationApprovalDecision,
        evidence: IdentityLinkFreshAuthEvidence
    ) async throws -> Object {
        let approval = try await approvalJSON(created.proposal, by: approver, decision, evidence: evidence)
        let result = try await group.set(
            keypath: decision == .approve ? GroupEntityContract.proposalApprove : GroupEntityContract.proposalReject,
            value: decidePayload(created.proposalID, approval),
            requester: approver
        )
        guard case .object(let object)? = result else {
            throw GroupEntityTestFailure(what: "the decision was not answered: \(String(describing: result))")
        }
        return object
    }

    /// What an owner's device does: it asks the cell for a challenge, the
    /// passkey answers it, and the answer goes in the approval.
    private func decideWithPasskey(
        _ created: CreatedProposal,
        in staged: PasskeyStage,
        as approver: Identity,
        _ decision: OrganizationApprovalDecision = .approve,
        counts: Bool = true
    ) async throws -> Object {
        let expected = try await prompt(created, decision, approver, in: staged.group)
        let assertion = try await staged.passkey(approver).assertion(
            challenge: expected, counts: counts, store: staged.store)
        return try await send(
            created, in: staged.group, as: approver, decision,
            evidence: assertion.evidence(challenge: expected, performedAt: clock.now)
        )
    }

    private func record(_ group: GroupEntityCell, _ created: CreatedProposal) throws -> GroupProposalRecord {
        try XCTUnwrap(group.currentLog.records.first { $0.proposal.proposalID == created.proposalID })
    }

    // MARK: Accepted

    func testAnOwnerApprovesWithTheirPasskeyAndTheRoleIsSigned() async throws {
        let staged = try await makePasskeyStage()
        let founder = staged.stage.founder
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: staged.group, as: founder)

        let decided = try await decideWithPasskey(created, in: staged, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertNotEqual(decided[Proposal.resultRef], .null)
        XCTAssertNotNil(decided[Proposal.resultRef])

        let kept = try XCTUnwrap(try record(staged.group, created).approvals.first)
        XCTAssertEqual(kept.approver.uuid, founder.uuid)
        XCTAssertEqual(kept.freshAuthEvidence?.method, TestPasskeyVerifier.method)
        XCTAssertEqual(kept.freshAuthEvidence?.credentialID, try staged.passkey(founder).credentialID)
        XCTAssertEqual(staged.store.lookups, [try staged.passkey(founder).credentialID])
        XCTAssertEqual(staged.store.signCount(of: try staged.passkey(founder)), 1)
    }

    func testARejectionTakesAPasskeyToo() async throws {
        let staged = try await makePasskeyStage()
        let founder = staged.stage.founder
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: staged.group, as: founder)

        // The stub's marker over an issued challenge is not a passkey to
        // the verifier.
        let marker = try await freshAuth(created.proposal, .reject, approver: founder, in: staged.group)
        await assertGroupError(.refused("fresh_auth_invalid"), "a rejection without a passkey assertion") {
            try await self.send(created, in: staged.group, as: founder, .reject, evidence: marker)
        }
        XCTAssertEqual(try record(staged.group, created).status, .pending)

        let decided = try await decideWithPasskey(created, in: staged, as: founder, .reject)
        XCTAssertEqual(decided[Proposal.status], .string("rejected"))
    }

    // MARK: Refused

    func testAnAssertionForAnotherDecisionProposalOrApproverIsRefused() async throws {
        let staged = try await makePasskeyStage(founderNames: ["kjetil", "petter"])
        let (group, kjetil, petter) = (staged.group, staged.stage.founders[0], staged.stage.founders[1])
        let student = await identity("student:ola", displayName: "Ola Student")
        let other = await identity("student:kari", displayName: "Kari Student")
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: kjetil)
        let second = try await createProposal(try roleRequest(subject: other), in: group, as: kjetil)
        let now = clock.now

        let wrong: [(String, Data, TestPasskey)] = [
            ("an assertion given to reject", try await prompt(created, .reject, kjetil, in: group), try staged.passkey(kjetil)),
            ("an assertion for another proposal", try await prompt(second, .approve, kjetil, in: group), try staged.passkey(kjetil)),
            ("another owner's assertion", try await prompt(created, .approve, petter, in: group), try staged.passkey(petter)),
        ]
        for (what, answered, passkey) in wrong {
            let assertion = try await passkey.assertion(challenge: answered, store: staged.store)
            // Presented as what it answered, and relabelled as the approval.
            // The second use of the outstanding nonce uses it up, so each
            // attempt has its own.
            for relabelled in [false, true] {
                let expected = try await prompt(created, .approve, kjetil, in: group)
                await assertGroupError(.refused("fresh_auth_challenge_mismatch"), what) {
                    try await self.send(
                        created, in: group, as: kjetil, .approve,
                        evidence: assertion.evidence(challenge: relabelled ? expected : answered, performedAt: now)
                    )
                }
            }
        }
        XCTAssertEqual(try record(group, created).approvals.count, 0)
        XCTAssertEqual(try record(group, created).status, .pending)
        XCTAssertEqual(staged.store.lookups, [], "the cell refused before any passkey was looked up")

        let decided = try await decideWithPasskey(created, in: staged, as: kjetil)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    func testAnAssertionTheVerifierRefusesLeavesTheProposalUndecided() async throws {
        let staged = try await makePasskeyStage(founderNames: ["kjetil", "petter"])
        let (group, kjetil, petter) = (staged.group, staged.stage.founders[0], staged.stage.founders[1])
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: group, as: kjetil)
        let passkey = try staged.passkey(kjetil)
        let stranger = try await makePasskey("stranger")
        let store = staged.store

        let refused: [(String, (Data) async throws -> TestPasskey.Assertion)] = [
            ("another origin", {
                try await passkey.assertion(challenge: $0, origin: "https://evil.example.test", store: store)
            }),
            ("another relying party", {
                try await passkey.assertion(challenge: $0, relyingPartyID: "evil.example.test", store: store)
            }),
            ("no user verification", {
                try await passkey.assertion(challenge: $0, userVerified: false, store: store)
            }),
            ("a passkey enrolled for another owner", {
                try await staged.passkey(petter).assertion(challenge: $0, store: store)
            }),
            ("a passkey nobody enrolled", {
                try await stranger.assertion(challenge: $0, store: store)
            }),
            ("a stranger's signature under the owner's credential id", {
                var forged = try await stranger.assertion(challenge: $0, store: store)
                forged.credentialID = passkey.credentialID
                return forged
            }),
            ("a tampered signature", {
                var tampered = try await passkey.assertion(challenge: $0, store: store)
                tampered.signature[tampered.signature.count - 1] ^= 0x01
                return tampered
            }),
        ]
        for (what, make) in refused {
            let expected = try await prompt(created, .approve, kjetil, in: group)
            let assertion = try await make(expected)
            await assertGroupError(.refused("fresh_auth_invalid"), what) {
                try await self.send(
                    created, in: group, as: kjetil, .approve,
                    evidence: assertion.evidence(challenge: expected, performedAt: clock.now)
                )
            }
        }
        XCTAssertEqual(try record(group, created).approvals.count, 0)
        XCTAssertEqual(try record(group, created).status, .pending)
        XCTAssertEqual(staged.store.signCount(of: passkey), 0)

        let decided = try await decideWithPasskey(created, in: staged, as: kjetil)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    func testAStaleAssertionIsRefused() async throws {
        let staged = try await makePasskeyStage()
        let founder = staged.stage.founder
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: staged.group, as: founder)
        let now = clock.now

        var expected = try await prompt(created, .approve, founder, in: staged.group)
        var assertion = try await staged.passkey(founder).assertion(challenge: expected, store: staged.store)
        await assertGroupError(.refused("fresh_auth_stale"), "an assertion older than the window") {
            try await self.send(
                created, in: staged.group, as: founder, .approve,
                evidence: assertion.evidence(
                    challenge: expected,
                    performedAt: now.addingTimeInterval(-(GroupApprovalChallenge.maximumAge + 1))
                )
            )
        }
        expected = try await prompt(created, .approve, founder, in: staged.group)
        assertion = try await staged.passkey(founder).assertion(challenge: expected, store: staged.store)
        await assertGroupError(.refused("fresh_auth_in_future"), "an assertion from the future") {
            try await self.send(
                created, in: staged.group, as: founder, .approve,
                evidence: assertion.evidence(challenge: expected, performedAt: now.addingTimeInterval(5))
            )
        }
        XCTAssertEqual(staged.store.lookups, [])
        XCTAssertEqual(try record(staged.group, created).status, .pending)
    }

    func testAnAssertionIsUsedOnce() async throws {
        let staged = try await makePasskeyStage(founderNames: ["kjetil", "petter"])
        let (group, kjetil, petter) = (staged.group, staged.stage.founders[0], staged.stage.founders[1])
        let sara = await identity("founder:sara", displayName: "sara")
        // A new owner needs every owner, so one approval leaves it waiting.
        let created = try await createProposal(amendRequest(addOwner: try descriptor(sara)), in: group, as: kjetil)
        let expected = try await prompt(created, .approve, kjetil, in: group)
        // A passkey that does not count, as a synced passkey: the sign
        // counter cannot be what refuses the second use.
        let assertion = try await staged.passkey(kjetil).assertion(challenge: expected, counts: false, store: staged.store)
        let evidence = assertion.evidence(challenge: expected, performedAt: clock.now)

        let first = try await send(created, in: group, as: kjetil, .approve, evidence: evidence)
        XCTAssertEqual(first[Proposal.status], .string("pending"))
        XCTAssertEqual(staged.store.signCount(of: try staged.passkey(kjetil)), 0)

        // The same assertion again: the group has his decision.
        await assertGroupError(.refused("already_decided"), "the same assertion a second time") {
            try await self.send(created, in: group, as: kjetil, .approve, evidence: evidence)
        }
        XCTAssertEqual(try record(group, created).approvals.count, 1)
        // A new prompt is not given to an owner who has decided.
        await assertGroupError(.refused("already_decided"), "a second decision by the same owner") {
            try await self.decideWithPasskey(created, in: staged, as: kjetil, counts: false)
        }
        XCTAssertEqual(try record(group, created).approvals.count, 1)

        // The other owner cannot stand in with the first owner's passkey.
        let petters = try await prompt(created, .approve, petter, in: group)
        let borrowed = try await staged.passkey(kjetil).assertion(challenge: petters, store: staged.store)
        await assertGroupError(.refused("fresh_auth_invalid"), "the first owner's passkey for the second owner") {
            try await self.send(
                created, in: group, as: petter, .approve,
                evidence: borrowed.evidence(challenge: petters, performedAt: clock.now)
            )
        }
        XCTAssertEqual(try record(group, created).approvals.count, 1)

        let second = try await decideWithPasskey(created, in: staged, as: petter)
        XCTAssertEqual(second[Proposal.status], .string("signed"))
        XCTAssertEqual(try record(group, created).approvals.map(\.approver.uuid), [kjetil.uuid, petter.uuid])
    }

    /// The passkey proof was good and the group's store did not answer, so
    /// no decision was kept. The owner answers a new prompt right away and
    /// the decision counts; they are not told their passkey proof is invalid
    /// for the rest of the window.
    func testADecisionThatCouldNotBeStoredCanBeMadeAgainWithANewPrompt() async throws {
        let staged = try await makePasskeyStage()
        let storage = try XCTUnwrap(front)
        let founder = staged.stage.founder
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: staged.group, as: founder)
        let expected = try await prompt(created, .approve, founder, in: staged.group)
        // A synced passkey: it does not count.
        let lost = try await staged.passkey(founder).assertion(challenge: expected, counts: false, store: staged.store)
            .evidence(challenge: expected, performedAt: clock.now)

        storage.dropWrites = true
        await assertGroupError(.persistenceUnavailable, "an approval the log could not store") {
            try await self.send(created, in: staged.group, as: founder, .approve, evidence: lost)
        }
        XCTAssertEqual(try record(staged.group, created).approvals, [])
        storage.dropWrites = false

        // The nonce the assertion answered is used, also when the decision
        // it stood for was not kept.
        await assertGroupError(.refused("fresh_auth_nonce_missing"), "the assertion that was already accepted") {
            try await self.send(created, in: staged.group, as: founder, .approve, evidence: lost)
        }
        let decided = try await decideWithPasskey(created, in: staged, as: founder, counts: false)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }

    func testACounterThatWentBackIsRefused() async throws {
        let staged = try await makePasskeyStage()
        let founder = staged.stage.founder
        let passkey = try staged.passkey(founder)
        staged.store.enroll(passkey, for: founder.uuid, signCount: 9)
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: staged.group, as: founder)

        var expected = try await prompt(created, .approve, founder, in: staged.group)
        let behind = try await passkey.assertion(challenge: expected, signCount: 4, store: staged.store)
        await assertGroupError(.refused("fresh_auth_invalid"), "a copy of the passkey that is behind") {
            try await self.send(
                created, in: staged.group, as: founder, .approve,
                evidence: behind.evidence(challenge: expected, performedAt: clock.now)
            )
        }
        XCTAssertEqual(staged.store.signCount(of: passkey), 9)

        expected = try await prompt(created, .approve, founder, in: staged.group)
        let ahead = try await passkey.assertion(challenge: expected, signCount: 10, store: staged.store)
        let decided = try await send(
            created, in: staged.group, as: founder, .approve,
            evidence: ahead.evidence(challenge: expected, performedAt: clock.now)
        )
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
        XCTAssertEqual(staged.store.signCount(of: passkey), 10)
    }

    func testAPasskeyTableThatDoesNotAnswerApprovesNothing() async throws {
        let staged = try await makePasskeyStage()
        let founder = staged.stage.founder
        let student = await identity("student:ola", displayName: "Ola Student")
        let created = try await createProposal(try roleRequest(subject: student), in: staged.group, as: founder)

        staged.store.failsLookups = true
        await assertGroupError(.refused("fresh_auth_invalid"), "an approval while the passkey table is down") {
            try await self.decideWithPasskey(created, in: staged, as: founder, counts: false)
        }
        XCTAssertEqual(try record(staged.group, created).status, .pending)
        staged.store.failsLookups = false

        let decided = try await decideWithPasskey(created, in: staged, as: founder)
        XCTAssertEqual(decided[Proposal.status], .string("signed"))
    }
}
