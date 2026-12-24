// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@_spi(HAVENRuntime) @testable import CellBase

final class GroupInvitationTests: XCTestCase {
    private final class Room: GeneralCell {
        var text = "initial"

        required init(owner: Identity) async {
            await super.init(owner: owner)
            agreementTemplate.conditions = [GeneralCell.groupInvitationCondition]
            agreementTemplate.duration = 600
            agreementTemplate.grants = [
                Grant(keypath: "text", permission: "rw--"),
                Grant(keypath: "feed", permission: "r---"),
                Grant(keypath: "isMember", permission: "r---"),
                // Deliberately broad legacy grants must not confer administration.
                Grant(keypath: "members", permission: "rw--"),
                Grant(keypath: "group", permission: "rw--"),
                Grant(keypath: "group.invite", permission: "-w--"),
                Grant(keypath: "group.revokeInvitation", permission: "-w--"),
                Grant(keypath: "group.removeMember", permission: "-w--")
            ]
            agreementAdmissionPolicy = .automaticWhenConditionsMet
        }

        required init(from decoder: Decoder) throws { try super.init(from: decoder) }

        override var agreementAdmissionOpenGrants: [String: String] { ["text": "r-------"] }

        override func validateCellSpecificAccess(_ requestedAccess: String, at keypath: String,
                                                 for identity: Identity) async -> Bool {
            keypath == "text" && agreementTemplate.conditions.isEmpty
        }

        override func installCellRuntimeBindingsForAccess() async throws {
            try await enableGroupInvitations()
            let string = ExploreContract.schema(type: "string")
            await registerGet(key: "text", owner: storedOwnerIdentity, returns: string) { [weak self] _ in
                .string(self?.text ?? "")
            }
            await registerSet(key: "text", owner: storedOwnerIdentity, input: string, returns: string) { [weak self] _, value in
                guard let self, case let .string(text) = value else { throw FlowError.denied }
                self.text = text
                return value
            }
        }
    }

    private func person(_ label: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var person = Identity(uuid, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &person, for: "private")
        return person
    }

    private func fixture() async -> (Room, Identity, Identity) {
        let owner = await person("owner")
        let guest = await person("guest")
        return (await Room(owner: owner), owner, guest)
    }

    private func attach(_ room: Room, _ person: Identity, _ expected: ConnectState) async throws {
        let source = await GeneralCell(owner: person)
        let result = try await source.attach(emitter: room, label: "room", requester: person)
        XCTAssertEqual(result, expected)
    }

    private func exercise(_ room: Room, _ person: Identity, _ text: String) async throws {
        let result = try await room.set(keypath: "text", value: .string(text), requester: person)
        XCTAssertEqual(ExploreContract.string(from: result), text)
        let read = try await room.get(keypath: "text", requester: person)
        XCTAssertEqual(ExploreContract.string(from: read), text)
    }

    private func denied(_ room: Room, _ person: Identity) async throws {
        do {
            _ = try await room.get(keypath: "text", requester: person)
            XCTFail("Read without authority")
        } catch CellAuthorizationError.denied { }
        do {
            _ = try await room.set(keypath: "text", value: .string("unexpected"), requester: person)
            XCTFail("Write without authority")
        } catch CellAuthorizationError.denied { }
    }

    private func membership(_ room: Room, _ person: Identity, _ expected: Bool) async throws {
        let byIdentity = await room.isMember(identity: person, requester: person)
        let byUUID = await room.isMember(uuid: person.uuid, requester: person)
        let state = await room.admit(context: ConnectContext(source: nil, target: room, identity: person))
        XCTAssertEqual(byIdentity, expected)
        XCTAssertEqual(byUUID, expected)
        XCTAssertEqual(state, expected ? .connected : .signContract)
        if expected { try await exercise(room, person, "member") }
        else { try await denied(room, person) }
    }

    private func restore(_ room: Room, changing edit: (inout [String: Any]) throws -> Void = { _ in }) throws -> Room {
        let data = try JSONEncoder().encode(room)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        try edit(&json)
        return try JSONDecoder().decode(Room.self, from: JSONSerialization.data(withJSONObject: json))
    }

    func testMembershipAdmissionAndAccessRequireSameProvenKey() async throws {
        let (room, owner, guest) = await fixture()
        let wrong = await person("other key", uuid: guest.uuid)
        try await room.invite(guest.publicIdentitySnapshot(), expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        try await membership(room, guest, true)
        let stranger = await person("stranger")
        for other in [wrong, stranger, guest.publicIdentitySnapshot()] {
            try await membership(room, other, false)
            let answer = await room.isMember(identity: other, requester: owner)
            XCTAssertFalse(answer)
        }
        try await attach(room, wrong, .signContract)
        try await membership(room, guest, true)
    }

    func testMemberListMatchesVerifiedKeyAfterExpiryAndTemplateChange() async throws {
        let (room, owner, guest) = await fixture()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        room.authorizationClock = { start }
        try await room.invite(guest, expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        let restored = try restore(room)
        let bound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(bound)
        func check(_ expected: Bool) async {
            let snapshot = await restored.currentAuthorizationSnapshot()
            let members = await restored.authorizationMembers()
            let allowed = await restored.isMember(identity: guest, requester: owner)
            XCTAssertEqual(snapshot.contracts.count, 1)
            XCTAssertEqual(snapshot.members.count, expected ? 1 : 0)
            XCTAssertEqual(members.contains { $0.referencesSameSigningIdentity(as: guest) }, expected)
            XCTAssertEqual(allowed, expected)
        }
        restored.authorizationClock = { start }
        await check(true)
        restored.agreementTemplate.duration = 599
        await check(false)
        restored.agreementTemplate.duration = 600
        await check(true)
        restored.authorizationClock = { start.addingTimeInterval(601) }
        await check(false)
    }

    func testMemberListRejectsRestoredBadSignatureAndBothRevocationCutoffs() async throws {
        let (room, owner, guest) = await fixture()
        try await room.invite(guest, expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        let snapshot = await room.currentAuthorizationSnapshot()
        var contract = try XCTUnwrap(snapshot.contracts.first)
        let fingerprint = try XCTUnwrap(guest.signingPublicKeyFingerprint)
        let revoked = try restore(room) { $0["revokedBefore"] = [guest.uuid: contract.issuedAt] }
        let revokedKey = try restore(room) { image in
            var group = try XCTUnwrap(image["groupInvitations"] as? [String: Any])
            group["revokedKeys"] = [guest.uuid: [fingerprint: contract.issuedAt]]
            image["groupInvitations"] = group
        }
        contract.signature = Data(repeating: 0, count: 64)
        let forged = try restore(room) { image in
            image["contracts"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([contract]))
        }
        for cell in [revoked, revokedKey, forged] {
            let bound = await cell.bindStoredOwnerToRuntimeIdentity(owner)
            XCTAssertTrue(bound)
            let state = await cell.currentAuthorizationSnapshot()
            XCTAssertEqual(state.contracts.count, 1)
            XCTAssertTrue(state.members.isEmpty)
            let allowed = await cell.isMember(identity: guest, requester: owner)
            XCTAssertFalse(allowed)
        }
    }

    func testRestoredContractsRebuildIndexAndPendingInvitationSurvives() async throws {
        let (room, owner, guest) = await fixture()
        let second = await person("pending")
        for p in [guest, second] { try await room.invite(p, expiresAt: nil, requester: owner) }
        try await attach(room, guest, .connected)
        let restored = try restore(room) { $0["members"] = [] }
        try await attach(restored, guest, .connected)
        try await membership(restored, guest, true)
        let snapshot = await restored.currentAuthorizationSnapshot()
        XCTAssertEqual(snapshot.members.map(\.uuid), [guest.uuid])
        try await membership(restored, second, false)
        let rebound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(rebound)
        try await attach(restored, second, .connected)
        let withoutContracts = try restore(restored) { $0["contracts"] = [] }
        let empty = await withoutContracts.currentAuthorizationSnapshot()
        XCTAssertTrue(empty.members.isEmpty)
        try await membership(withoutContracts, guest, false)
    }

    // Wrap each participant's own signer. Only a contract payload can stop at
    // the gate, so removal can still prove the owner while signing is paused.
    private actor Signer: IdentityVaultProtocol {
        let base: IdentityVaultProtocol
        var arrival: XCTestExpectation?
        var blocked: CheckedContinuation<Void, Never>?
        private(set) var challenges: [IdentitySigningChallenge] = []

        init(_ base: IdentityVaultProtocol, pause: XCTestExpectation? = nil) {
            self.base = base
            arrival = pause
        }

        func release() {
            arrival = nil
            blocked?.resume()
            blocked = nil
        }

        func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
            if let challenge = try? JSONDecoder().decode(IdentitySigningChallenge.self, from: messageData) {
                challenges.append(challenge)
            } else if let arrival {
                self.arrival = nil
                await withCheckedContinuation { continuation in
                    blocked = continuation
                    arrival.fulfill()
                }
            }
            return try await base.signMessageForIdentity(messageData: messageData, identity: identity)
        }

        func identityVaultReference() async -> String? { await base.identityVaultReference() }
        func initialize() async -> IdentityVaultProtocol { self }
        func addIdentity(identity: inout Identity, for context: String) async { XCTFail("Unexpected registration") }
        func saveIdentity(_ identity: Identity) async { XCTFail("Unexpected persistence") }
        func identity(for context: String, makeNewIfNotFound: Bool) async -> Identity? { nil }
        func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
            try await base.verifySignature(signature: signature, messageData: messageData, for: identity)
        }
        func randomBytes64() async -> Data? { await base.randomBytes64() }
        func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) { throw IdentityVaultError.wrongVault }
    }

    func testUninvitedAndWrongKeyGetSameChallengeAndDenial() async throws {
        let (room, owner, guest) = await fixture()
        try await room.invite(guest, expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        let wrong = await person("wrong key", uuid: guest.uuid)
        let stranger = await person("stranger")
        let removed = await person("removed")
        let expired = await person("expired")
        try await room.invite(removed, expiresAt: nil, requester: owner)
        try await attach(room, removed, .connected)
        try await room.removeMember(uuid: removed.uuid, signingKeyFingerprint: nil, requester: owner)
        try await room.invite(expired, expiresAt: Date(timeIntervalSince1970: 1), requester: owner)
        var traces = [[[String]]]()
        for p in [wrong, stranger, removed, expired] {
            let signer = Signer(try XCTUnwrap(p.identityVault))
            p.identityVault = signer
            try await attach(room, p, .signContract)
            let admission = await room.addAgreement(try room.agreementTemplate.publicDescriptorSnapshot(), for: p)
            XCTAssertEqual(admission, .rejected)
            let access = await room.authorizationDecision(requestedAccess: "r---", at: "text", for: p)
            XCTAssertFalse(access.allowed)
            XCTAssertEqual(access.reasonCode, "agreement_or_proof_required")
            let challenges = await signer.challenges.filter { $0.resource == room.uuid }
            XCTAssertFalse(challenges.isEmpty)
            for challenge in challenges {
                XCTAssertEqual(challenge.identityUUID, p.uuid)
                XCTAssertEqual(challenge.publicKeyFingerprint, p.signingPublicKeyFingerprint)
                XCTAssertEqual(challenge.action, "checkIdentityOrigin")
            }
            XCTAssertEqual(Set(challenges.map(\.nonce)).count, challenges.count)
            traces.append(challenges.map { [$0.type, $0.purpose, $0.domain, $0.resource, $0.action, $0.audience] })
        }
        XCTAssertEqual(traces.count, 4)
        for trace in traces.dropFirst() { XCTAssertEqual(trace, traces[0]) }
    }

    func testInvitationAloneGrantsNeitherReadNorWrite() async throws {
        let (room, owner, guest) = await fixture()
        let invitation = try await room.invite(guest, expiresAt: nil, requester: owner)
        XCTAssertEqual(invitation.cellUUID, room.uuid)
        XCTAssertEqual(invitation.subjectUUID, guest.uuid)
        XCTAssertEqual(invitation.signingKeyFingerprint, guest.signingPublicKeyFingerprint)
        try await membership(room, guest, false)
        for p in [owner, guest] {
            do {
                _ = try await room.get(keypath: "group.admission.invited", requester: p)
                XCTFail("Fact was directly readable")
            } catch FlowError.denied { }
        }
        let other = await Room(owner: owner)
        try await attach(other, guest, .signContract)
        try await attach(room, guest, .connected)
        try await exercise(room, guest, "first agreement")
    }

    func testRemovalDuringFirstSignatureInvalidatesPendingAgreement() async throws {
        let (room, owner, guest) = await fixture()
        try await room.invite(guest, expiresAt: nil, requester: owner)
        let arrival = expectation(description: "owner signing contract")
        let gate = Signer(try XCTUnwrap(owner.identityVault), pause: arrival)
        owner.identityVault = gate
        let request = try room.agreementTemplate.publicDescriptorSnapshot()
        let pending = Task { await room.addAgreement(request, for: guest) }
        await fulfillment(of: [arrival], timeout: 3)
        do {
            try await room.removeMember(uuid: guest.uuid, signingKeyFingerprint: nil, requester: owner)
            try await room.invite(guest, expiresAt: nil, requester: owner)
        } catch {
            await gate.release()
            throw error
        }
        await gate.release()
        let result = await pending.value
        XCTAssertEqual(result, .rejected)
        try await membership(room, guest, false)
        try await attach(room, guest, .connected)
    }

    func testRemovalEndsFlowAndRequiresFreshInvitationAndAgreement() async throws {
        let (room, owner, guest) = await fixture()
        try await room.invite(guest, expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        let before = await room.currentAuthorizationSnapshot()
        let old = try XCTUnwrap(before.contracts.first)
        let received = expectation(description: "active flow")
        let ended = expectation(description: "flow denied")
        let flow = try await room.flow(requester: guest)
        let subscription = flow.sink(receiveCompletion: { completion in
            guard case let .failure(error) = completion else { return XCTFail("Expected failure") }
            XCTAssertEqual(error as? StreamState, .denied)
            ended.fulfill()
        }, receiveValue: { event in
            XCTAssertEqual(event.title, "before")
            received.fulfill()
        })
        defer { subscription.cancel() }
        room.pushFlowElement(FlowElement(title: "before", content: .string("one"), properties: nil), requester: owner)
        await fulfillment(of: [received], timeout: 3)
        try await room.removeMember(uuid: guest.uuid, signingKeyFingerprint: nil, requester: owner)
        await fulfillment(of: [ended], timeout: 3)
        try await membership(room, guest, false)
        try await attach(room, guest, .signContract)
        try await exercise(room, owner, "owner retained access")
        let restored = try restore(room)
        let rebound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(rebound)
        try await attach(restored, guest, .signContract)
        try await restored.invite(guest, expiresAt: nil, requester: owner)
        let replay = await restored.acceptExternallySignedAgreement(old, for: guest)
        XCTAssertEqual(replay, .rejected)
        try await attach(restored, guest, .connected)
        let after = await restored.currentAuthorizationSnapshot()
        let fresh = try XCTUnwrap(after.contracts.first)
        XCTAssertNotEqual(fresh.uuid, old.uuid)
        XCTAssertGreaterThan(fresh.issuedAt, try XCTUnwrap(after.revokedBefore[guest.uuid]))
        try await membership(restored, guest, true)
    }

    private func invitationInput(_ person: Identity) throws -> ValueType {
        let key = try XCTUnwrap(person.signingPublicKeyFingerprint)
        return .object(["subjectUUID": .string(person.uuid), "signingKeyFingerprint": .string(key)])
    }

    private func ownerOnly(_ operation: () async throws -> Void) async throws {
        do {
            try await operation()
            XCTFail("Expected owner proof requirement")
        } catch AdmissionFactError.ownerProofRequired { }
        catch CellAuthorizationError.denied { }
    }

    func testMemberAndUnprovenOwnerCannotAdministerThroughGrantsOrAPI() async throws {
        let (room, owner, guest) = await fixture()
        let member = await person("member")
        let next = await person("next")
        let invitation = try await room.invite(guest, expiresAt: nil, requester: owner)
        try await room.invite(member, expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        try await attach(room, member, .connected)
        let forged = await person("forged", uuid: owner.uuid)
        for p in [member, owner.publicIdentitySnapshot(), forged] {
            try await ownerOnly { try await room.invite(next, expiresAt: nil, requester: p) }
            try await ownerOnly { try await room.revokeInvitation(id: invitation.id, requester: p) }
            try await ownerOnly {
                try await room.removeMember(uuid: guest.uuid, signingKeyFingerprint: nil, requester: p)
            }
            await room.removeMember(member: guest, requester: p)
            await room.removeMember(uuid: guest.uuid, requester: p)
        }
        let operations: [(String, ValueType)] = [
            ("group.invite", try invitationInput(next)),
            ("group.revokeInvitation", .string(invitation.id)),
            ("group.removeMember", .object(["uuid": .string(guest.uuid)]))
        ]
        for (path, input) in operations {
            let contract = try await room.contract(for: path, method: .set, requester: owner)
            let schema = try XCTUnwrap(ExploreContract.object(from: contract)?[ExploreContract.Field.input])
            XCTAssertTrue(ExploreContractValidator.matches(value: input, schema: schema))
            for p in [member, owner.publicIdentitySnapshot(), forged] {
                try await ownerOnly { _ = try await room.set(keypath: path, value: input, requester: p) }
            }
        }
        for path in ["group", "group.invitations", "groupInvitations", "group.admission.invited"] {
            do {
                _ = try await room.get(keypath: path, requester: member)
                XCTFail("Exposed group data at \(path)")
            } catch GeneralCell.KeyValueErrors.notFound { }
            catch CellAuthorizationError.denied { }
            catch FlowError.denied { }
        }
        try await ownerOnly {
            _ = try await room.set(keypath: "removeMember.\(guest.uuid)", value: .bool(true), requester: member)
        }
        try await membership(room, guest, true)
        try await attach(room, next, .signContract)
        let result = try await room.set(keypath: "group.invite", value: invitationInput(next), requester: owner)
        let contract = try await room.contract(for: "group.invite", method: .set, requester: owner)
        let schema = try XCTUnwrap(ExploreContract.object(from: contract)?[ExploreContract.Field.returns])
        XCTAssertTrue(ExploreContractValidator.matches(value: result, schema: schema))
        let id = try XCTUnwrap(ExploreContract.string(from: ExploreContract.object(from: result)?["id"]))
        let withdrawn = try await room.set(keypath: "group.revokeInvitation", value: .string(id), requester: owner)
        XCTAssertEqual(ExploreContract.bool(from: withdrawn), true)
        try await attach(room, next, .signContract)
        let removed = try await room.set(keypath: "group.removeMember", value: .object(["uuid": .string(guest.uuid)]),
                                         requester: owner)
        XCTAssertEqual(ExploreContract.bool(from: removed), true)
        try await attach(room, guest, .signContract)
        try await membership(room, member, true)
    }

    func testEmptyTemplateDeniesLocalExternalRestoredAndOngoingAccess() async throws {
        let (room, owner, guest) = await fixture()
        try await room.invite(guest, expiresAt: nil, requester: owner)
        try await attach(room, guest, .connected)
        try await membership(room, guest, true)
        room.agreementTemplate.conditions = []
        try await membership(room, guest, false)
        try await exercise(room, owner, "owner")
        let request = try room.agreementTemplate.publicDescriptorSnapshot()
        let approved = await room.addAgreement(request, for: guest, authorizedBy: owner)
        XCTAssertEqual(approved, .rejected)
        request.grants = [Grant(keypath: "text", permission: "r---")]
        for policy in [AgreementAdmissionPolicy.ownerApprovalRequired, .ownerPublishedRead] {
            room.agreementAdmissionPolicy = policy
            let result = await room.addAgreement(request, for: guest)
            XCTAssertEqual(result, .rejected)
        }
        request.state = .signed
        request.signatories = [owner.publicIdentitySnapshot(), guest.publicIdentitySnapshot()]
        let contract = try await Contract.signed(agreement: request, issuer: owner, subject: guest,
                                                  domain: room.identityDomain, targetCellUUID: room.uuid)
        let authentic = await contract.verifyCryptographicSignature()
        XCTAssertTrue(authentic)
        let external = await room.acceptExternallySignedAgreement(contract, for: guest)
        XCTAssertEqual(external, .rejected)
        let restored = try restore(room) { json in
            json["contracts"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([contract]))
            json.removeValue(forKey: "groupInvitations") // pre-feature storage
        }
        let direct = await restored.validateAccess("r---", at: "text", for: guest)
        XCTAssertFalse(direct)
        try await membership(restored, guest, false)
        try await exercise(restored, owner, "owner after restore")
    }

    func testInvitationDeadlineOnlyAppliesToAdmission() async throws {
        let (room, owner, guest) = await fixture()
        let late = await person("late")
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        room.authorizationClock = { start }
        let deadline = start.addingTimeInterval(10)
        for p in [guest, late] { try await room.invite(p, expiresAt: deadline, requester: owner) }
        try await attach(room, guest, .connected)
        let restored = try restore(room)
        let rebound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(rebound)
        restored.authorizationClock = { deadline }
        try await attach(restored, late, .signContract)
        try await membership(restored, late, false)
        let firstEntry = await restored.addAgreement(try restored.agreementTemplate.publicDescriptorSnapshot(), for: late)
        XCTAssertEqual(firstEntry, .rejected)
        let shorter = try restored.agreementTemplate.publicDescriptorSnapshot()
        shorter.duration = 60
        let renewal = await restored.addAgreement(shorter, for: guest)
        XCTAssertEqual(renewal, .rejected)
        let extensionResult = await restored.addAgreement(try restored.agreementTemplate.publicDescriptorSnapshot(), for: guest)
        XCTAssertEqual(extensionResult, .signed)
        try await attach(restored, guest, .connected)
        try await membership(restored, guest, true)
        restored.authorizationClock = { deadline.addingTimeInterval(601) }
        try await membership(restored, guest, false)
        try await attach(restored, guest, .connected)
        try await membership(restored, guest, true)
        try await restored.removeMember(uuid: guest.uuid, signingKeyFingerprint: nil, requester: owner)
        try await attach(restored, guest, .signContract)
    }

    func testExpiredContractRenewsOnlyUntilRemovalOrWithdrawal() async throws {
        for withdraw in [false, true] {
            let (room, owner, guest) = await fixture()
            let start = Date(timeIntervalSince1970: 1_800_000_000)
            room.authorizationClock = { start }
            let deadline = start.addingTimeInterval(10)
            let decision = try await room.invite(guest, expiresAt: deadline, requester: owner)
            let wrong = await person("other key", uuid: guest.uuid)
            try await room.invite(wrong, expiresAt: deadline, requester: owner)
            try await attach(room, guest, .connected)
            let original = await room.currentAuthorizationSnapshot()
            let old = try XCTUnwrap(original.contracts.first)
            room.authorizationClock = { start.addingTimeInterval(601) }
            try await attach(room, wrong, .signContract)
            try await attach(room, guest, .connected)
            let renewed = await room.currentAuthorizationSnapshot()
            let fresh = try XCTUnwrap(renewed.contracts.first)
            XCTAssertNotEqual(fresh.uuid, old.uuid)
            XCTAssertGreaterThan(fresh.issuedAt, old.expiresAt)
            try await membership(room, guest, true)
            if withdraw {
                try await room.revokeInvitation(id: decision.id, requester: owner)
            } else {
                let key = try XCTUnwrap(guest.signingPublicKeyFingerprint)
                try await room.removeMember(uuid: guest.uuid, signingKeyFingerprint: key, requester: owner)
            }
            try await attach(room, guest, .signContract)
            try await membership(room, guest, false)
            try await exercise(room, owner, "owner")
            room.authorizationClock = { start.addingTimeInterval(620) }
            try await room.invite(guest, expiresAt: nil, requester: owner)
            try await attach(room, guest, .connected)
            try await membership(room, guest, true)
        }
    }

    func testRenewalAfterDeadlineVerifiesRestoredContractAndNewTemplate() async throws {
        let (room, owner, guest) = await fixture()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        room.authorizationClock = { start }
        try await room.invite(guest, expiresAt: start.addingTimeInterval(10), requester: owner)
        try await attach(room, guest, .connected)
        let state = await room.currentAuthorizationSnapshot()
        var prior = try XCTUnwrap(state.contracts.first)
        let fingerprint = try XCTUnwrap(guest.signingPublicKeyFingerprint)
        let revoked = try restore(room) { image in
            var group = try XCTUnwrap(image["groupInvitations"] as? [String: Any])
            group["revokedKeys"] = [guest.uuid: [fingerprint: prior.issuedAt]]
            image["groupInvitations"] = group
        }
        prior.signature = Data(repeating: 0, count: 64)
        let forged = try restore(room) { image in
            image["contracts"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode([prior]))
        }
        let genuine = try restore(room)
        for cell in [revoked, forged, genuine] {
            cell.authorizationClock = { start.addingTimeInterval(20) }
            let bound = await cell.bindStoredOwnerToRuntimeIdentity(owner)
            XCTAssertTrue(bound)
            cell.agreementTemplate.duration = 120
            try await membership(cell, guest, false)
            try await attach(cell, guest, cell === genuine ? .connected : .signContract)
            try await membership(cell, guest, cell === genuine)
        }
        let current = await genuine.currentAuthorizationSnapshot()
        let replacement = try XCTUnwrap(current.contracts.first)
        XCTAssertEqual(replacement.agreement.duration, 120)
        XCTAssertLessThan(replacement.expiresAt, prior.expiresAt)
    }

    func testExternalRenewalAfterDeadlineRequiresInstalledSubject() async throws {
        let (room, owner, guest) = await fixture()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        room.authorizationClock = { start }
        try await room.invite(guest, expiresAt: start.addingTimeInterval(10), requester: owner)
        let pending = try restore(room)
        try await attach(room, guest, .connected)
        let now = start.addingTimeInterval(601)
        let request = try room.agreementTemplate.publicDescriptorSnapshot()
        request.state = .signed
        request.signatories = [owner.publicIdentitySnapshot(), guest.publicIdentitySnapshot()]
        let signed = try await Contract.signed(agreement: request, issuer: owner, subject: guest,
                                               domain: room.identityDomain, issuedAt: now, targetCellUUID: room.uuid)
        for cell in [pending, room] {
            cell.authorizationClock = { now }
            let result = await cell.acceptExternallySignedAgreement(signed, for: guest)
            XCTAssertEqual(result, cell === room ? .signed : .rejected)
            try await membership(cell, guest, cell === room)
        }
    }

    func testSingleKeyRemovalPersistsAndLegacyRemovalCoversAllKeys() async throws {
        let (room, owner, guest) = await fixture()
        let other = await person("second key", uuid: guest.uuid)
        for p in [guest, other] {
            try await room.invite(p, expiresAt: nil, requester: owner)
            try await attach(room, p, .connected)
        }
        let installed = await room.currentAuthorizationSnapshot()
        XCTAssertEqual(installed.members.count, 2)
        let old = try XCTUnwrap(installed.contracts.first { $0.subject.referencesSameSigningIdentity(as: guest) })
        let fingerprint = try XCTUnwrap(guest.signingPublicKeyFingerprint)
        try await room.removeMember(uuid: guest.uuid, signingKeyFingerprint: fingerprint, requester: owner)
        let restored = try restore(room)
        let rebound = await restored.bindStoredOwnerToRuntimeIdentity(owner)
        XCTAssertTrue(rebound)
        try await membership(restored, other, true)
        try await attach(restored, guest, .signContract)
        try await restored.invite(guest, expiresAt: nil, requester: owner)
        let replay = await restored.acceptExternallySignedAgreement(old, for: guest)
        XCTAssertEqual(replay, .rejected)
        try await attach(restored, guest, .connected)
        await restored.removeMember(member: other, requester: owner)
        for p in [guest, other] {
            try await membership(restored, p, false)
            try await attach(restored, p, .signContract)
        }
    }

    func testRevokingSupersededInvitationCannotWithdrawReplacement() async throws {
        let (room, owner, guest) = await fixture()
        let old = try await room.invite(guest, expiresAt: nil, requester: owner)
        let current = try await room.invite(guest, expiresAt: nil, requester: owner)
        XCTAssertNotEqual(old.id, current.id)
        do {
            try await room.revokeInvitation(id: old.id, requester: owner)
            XCTFail("Superseded ID was accepted")
        } catch FlowError.denied { }
        try await attach(room, guest, .connected)
        try await room.revokeInvitation(id: current.id, requester: owner)
        try await membership(room, guest, false)
        try await attach(room, guest, .signContract)
    }

    func testExternalAdmissionRequiresLiveInvitationAndProvenPresenter() async throws {
        let (room, owner, guest) = await fixture()
        let request = try room.agreementTemplate.publicDescriptorSnapshot()
        request.state = .signed
        request.signatories = [owner.publicIdentitySnapshot(), guest.publicIdentitySnapshot()]
        let signed = try await Contract.signed(agreement: request, issuer: owner, subject: guest,
                                               domain: room.identityDomain, targetCellUUID: room.uuid)
        let missing = await room.acceptExternallySignedAgreement(signed, for: guest)
        XCTAssertEqual(missing, .rejected)
        try await room.invite(guest, expiresAt: nil, requester: owner)
        let restored = try restore(room)
        let unproven = await restored.acceptExternallySignedAgreement(signed, for: guest.publicIdentitySnapshot())
        XCTAssertEqual(unproven, .rejected)
        let accepted = await restored.acceptExternallySignedAgreement(signed, for: guest)
        XCTAssertEqual(accepted, .signed)
        try await membership(restored, guest, true)
    }

    func testInvitationBindingIsOptInAndSelectionBelongsToTemplate() async throws {
        let (room, owner, guest) = await fixture()
        let plain = await GeneralCell(owner: owner)
        do {
            try await plain.enableGroupInvitations()
            XCTFail("Enabled outside runtime binding")
        } catch AdmissionFactError.invalidRegistration { }
        do {
            try await plain.invite(guest, expiresAt: nil, requester: owner)
            XCTFail("Invited on disabled cell")
        } catch AdmissionFactError.invalidRegistration { }
        let keys = try await plain.keys(requester: owner)
        XCTAssertFalse(keys.contains("group.invite"))
        let data = try JSONEncoder().encode(plain)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertNil(json["groupInvitations"])
        try await room.setAdmissionFacts([], requester: owner)
        try await room.invite(guest, expiresAt: nil, requester: owner)
        XCTAssertTrue(room.agreementTemplate.conditions.isEmpty)
        let denied = await room.addAgreement(try room.agreementTemplate.publicDescriptorSnapshot(), for: guest)
        XCTAssertEqual(denied, .rejected)
        try await room.setAdmissionFacts(["invited"], requester: owner)
        let selected = try await room.admissionFacts(requester: owner)
        XCTAssertEqual(selected, ["invited"])
        try await attach(room, guest, .connected)
    }
}
