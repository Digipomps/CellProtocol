// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@testable import CellBase

final class GeneralCellAdmissionFactTests: XCTestCase {
    private actor Facts {
        enum Failure: Error { case unavailable }
        private var member: Identity?
        private var unavailable = false
        private(set) var calls = 0

        func update(_ identity: Identity?, unavailable: Bool = false) {
            member = identity?.publicIdentitySnapshot()
            self.unavailable = unavailable
        }

        private var arrivals: XCTestExpectation?
        private var paused: [CheckedContinuation<Void, Never>] = []

        func pauseEvaluations(notifying arrivals: XCTestExpectation) {
            self.arrivals = arrivals
        }

        func releaseEvaluations() {
            arrivals = nil
            let waiting = paused
            paused.removeAll()
            for continuation in waiting { continuation.resume() }
        }

        func evaluate(_ subject: VerifiedAdmissionSubject) async throws -> Bool {
            if let arrivals {
                await withCheckedContinuation { continuation in
                    paused.append(continuation)
                    arrivals.fulfill()
                }
            }
            calls += 1
            if unavailable { throw Failure.unavailable }
            guard let member else { return false }
            return subject.matches(member)
        }
    }

    private final class Probe: GeneralCell {
        let facts = Facts()
        var text = "initial"
        var rejectedRegistrations = 0
        var registered: AdmissionFactHandle?
        var colleague: AdmissionFactHandle?
        private var friendActive = true
        var afterRemoval: (() async -> Void)?
        var afterInactiveRead: (() async -> Void)?
        var independentFeedReader: Identity?
        private let lookupLock = NSLock()
        private var reads: [String] = []
        var ordinaryReads: [String] { lookupLock.withLock { reads } }

        override func get(keypath: String, requester: Identity) async throws -> ValueType {
            if keypath == "x" || keypath.hasPrefix("x.") {
                lookupLock.withLock { reads.append(keypath) }
                // Only the target's missing-source fallback would allow access.
                return .bool(keypath == "x.missing source error")
            }
            return try await super.get(keypath: keypath, requester: requester)
        }

        override func validateCellSpecificAccess(_ requestedAccess: String, at keypath: String,
                                                 for identity: Identity) async -> Bool {
            keypath == "feed" && requestedAccess == "r---"
                && independentFeedReader?.referencesSameSigningIdentity(as: identity) == true
        }

        override func didChangeAuthorizationMembership() async {
            await afterRemoval?()
        }

        func changeFriend(_ subject: Identity, active: Bool) async throws {
            let handle = try XCTUnwrap(registered)
            await withAdmissionFactChanges { report in
                friendActive = active
                if !active { report("friend", subject, handle) }
            }
        }

        override var agreementAdmissionOpenGrants: [String: String] { ["text": "r-------"] }

        required init(owner: Identity) async {
            await super.init(owner: owner)
            agreementTemplate.conditions = []
            agreementTemplate.grants = [
                Grant(keypath: "text", permission: "rw--"),
                Grant(keypath: "feed", permission: "r---"),
                Grant(keypath: "admission", permission: "rw--")
            ]
        }

        // Simulate a cell upgrade which retires one registered fact.
        private var registersColleague = true

        required init(from decoder: Decoder) throws {
            registersColleague = false
            try super.init(from: decoder)
        }

        override func installCellRuntimeBindingsForAccess() async throws {
            let string = ExploreContract.schema(type: "string")
            await registerGet(key: "text", owner: storedOwnerIdentity, returns: string) { [weak self] _ in
                .string(self?.text ?? "")
            }
            await registerSet(key: "text", owner: storedOwnerIdentity, input: string, returns: string) { [weak self] _, value in
                guard let self, case let .string(text) = value else { throw FlowError.denied }
                self.text = text
                return value
            }
            let source = facts
            registered = try await registerAdmissionFact(name: "friend") { [weak self] subject in
                guard let self else { throw FlowError.denied }
                guard self.readAdmissionFactState({ self.friendActive }) else {
                    await self.afterInactiveRead?()
                    return false
                }
                return try await source.evaluate(subject)
            }
            if registersColleague {
                colleague = try await registerAdmissionFact(name: "colleague") { subject in
                    try await source.evaluate(subject)
                }
            }
            try await registerAdmissionFactSelection(keypath: "admission.selection")
            for (name, path) in [("friend", "second"), ("copy", "admission.friend"),
                                 ("existing", "text"), ("selection", "admission.selection"),
                                 ("context", "target.member"), ("dynamic", "key.$identity"),
                                 ("special", "isMember.x"), ("bad.name", "plain"),
                                 ("empty", "admission..key"), ("reserved", "entityExtension.ownerAttach.offer")] {
                do {
                    try await registerAdmissionFact(name: name, keypath: path) { _ in true }
                    XCTFail("Accepted invalid registration \(name) at \(path)")
                } catch AdmissionFactError.invalidRegistration {
                    rejectedRegistrations += 1
                }
            }
        }
    }

    private struct Fixture {
        let owner: Identity
        let member: Identity
        let cell: Probe
    }

    private func identity(_ label: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var identity = Identity(uuid, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: "private")
        return identity
    }

    private func fixture(publicOwner: Bool = false) async throws -> Fixture {
        let owner = await identity("owner")
        let member = await identity("member")
        let cell = await Probe(owner: publicOwner ? owner.publicIdentitySnapshot() : owner)
        try await cell.setAdmissionFacts(["friend"], requester: owner)
        await cell.facts.update(member)
        return Fixture(owner: owner, member: member, cell: cell)
    }

    private func admit(_ f: Fixture, as requester: Identity? = nil) async throws -> AgreementState {
        let request = try f.cell.agreementTemplate.publicDescriptorSnapshot()
        return await f.cell.addAgreement(request, for: requester ?? f.member)
    }

    private func assertDenied(_ cell: Probe, _ requester: Identity, write: Bool = false) async throws {
        do {
            if write {
                _ = try await cell.set(keypath: "text", value: .string("unexpected"), requester: requester)
            } else {
                _ = try await cell.get(keypath: "text", requester: requester)
            }
            XCTFail("Unexpected access to text")
        } catch CellAuthorizationError.denied { }
    }

    func testStrictExploreRegistrationAndAutomaticAgreement() async throws {
        let mode = CellBase.exploreContractEnforcementMode
        CellBase.exploreContractEnforcementMode = .strict
        defer { CellBase.exploreContractEnforcementMode = mode }
        let f = try await fixture()
        XCTAssertEqual(f.cell.rejectedRegistrations, 10)
        XCTAssertEqual(f.cell.registered?.condition.keypath, "target.admission.friend")
        let contract = try await f.cell.contract(for: "admission.friend", method: .get, requester: f.member)
        let schema = try XCTUnwrap(ExploreContract.object(from: contract))
        XCTAssertEqual(ExploreContract.schemaType(from: schema["returns"]), "bool")
        do {
            try await f.cell.registerAdmissionFact(name: "late") { _ in true }
            XCTFail("Registered outside runtime installation")
        } catch AdmissionFactError.invalidRegistration { }
        let state = try await admit(f)
        XCTAssertEqual(state, .signed)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    func testAttachDefersFactUntilTargetProvesSubject() async throws {
        let f = try await fixture()
        let absorber = await GeneralCell(owner: f.member)
        let state = try await absorber.attach(emitter: f.cell, label: "source", requester: f.member)
        XCTAssertEqual(state, .connected)
        let calls = await f.cell.facts.calls
        XCTAssertEqual(calls, 1)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    func testDirectReadsNeverEvaluateEvenWithParentGrantOrOwnerProof() async throws {
        let f = try await fixture()
        let state = try await admit(f)
        XCTAssertEqual(state, .signed)
        let stranger = await identity("stranger")
        let otherKey = await identity("other", uuid: f.member.uuid)
        let forged = f.member.publicIdentitySnapshot()
        XCTAssertNil(forged.identityVault)
        XCTAssertNotEqual(otherKey.signingPublicKeyFingerprint, f.member.signingPublicKeyFingerprint)
        let before = await f.cell.facts.calls
        XCTAssertGreaterThan(before, 0)
        for requester in [stranger, f.member, forged, otherKey, f.owner] {
            do {
                _ = try await f.cell.get(keypath: "admission.friend", requester: requester)
                XCTFail("Read a private admission fact")
            } catch FlowError.denied { }
        }
        let after = await f.cell.facts.calls
        XCTAssertEqual(after, before)
        let impostor = try await admit(f, as: otherKey)
        XCTAssertEqual(impostor, .rejected)
        let validKey = await f.cell.verifyRequesterIdentityControl(otherKey)
        XCTAssertTrue(validKey)
    }

    func testLiveProofPrecedesBothAdmissionAndOngoingEvaluation() async throws {
        let f = try await fixture()
        let forged = f.member.publicIdentitySnapshot()
        let rejected = try await admit(f, as: forged)
        XCTAssertEqual(rejected, .rejected)
        let initial = await f.cell.facts.calls
        XCTAssertEqual(initial, 0)
        let state = try await admit(f)
        XCTAssertEqual(state, .signed)
        let before = await f.cell.facts.calls
        await f.cell.facts.update(nil)
        try await assertDenied(f.cell, forged)
        let other = await identity("other", uuid: f.member.uuid)
        try await assertDenied(f.cell, other)
        let after = await f.cell.facts.calls
        XCTAssertEqual(after, before)
        await f.cell.facts.update(f.member)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    private actor RecordingVault: IdentityVaultProtocol {
        private let signer: IdentityVaultProtocol?
        private(set) var challenges: [Data] = []
        init(signer: IdentityVaultProtocol? = nil) { self.signer = signer }
        func initialize() async -> IdentityVaultProtocol { self }
        func addIdentity(identity: inout Identity, for identityContext: String) async {}
        func saveIdentity(_ identity: Identity) async {}
        func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? { nil }
        func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
            challenges.append(messageData)
            guard let signer else { throw IdentityVaultError.signingFailed }
            return try await signer.signMessageForIdentity(messageData: messageData, identity: identity)
        }
        func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool { false }
        func randomBytes64() async -> Data? { try? SecureRandom.data(count: 64) }
        func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) { throw IdentityVaultError.wrongVault }
    }

    func testPublicMemberAndNonmemberReceiveIdenticalOriginChallenges() async throws {
        let f = try await fixture()
        let outsider = await identity("outsider")
        let signed = try await admit(f)
        XCTAssertEqual(signed, .signed)
        let before = await f.cell.facts.calls
        for person in [f.member, outsider] {
            let reference = person.publicIdentitySnapshot()
            let vault = RecordingVault()
            reference.identityVault = vault
            let state = await f.cell.admit(context: ConnectContext(source: nil, target: f.cell, identity: reference))
            XCTAssertEqual(state, .signContract)
            let attempts = await vault.challenges
            XCTAssertEqual(attempts.count, 1)
            let proof = try IdentitySigningChallenge.validateSigningData(XCTUnwrap(attempts.first), for: person)
            XCTAssertEqual(proof.action, "checkIdentityOrigin")
            XCTAssertEqual(proof.resource, f.cell.uuid)
            let decision = await f.cell.authorizationDecision(requestedAccess: "r---", at: "text", for: reference)
            XCTAssertFalse(decision.allowed)
            XCTAssertEqual(decision.reasonCode, "agreement_or_proof_required")
            let member = await f.cell.isMember(identity: reference, requester: f.owner)
            XCTAssertFalse(member)
            let all = await vault.challenges
            XCTAssertEqual(all.count, 3)
        }
        let after = await f.cell.facts.calls
        XCTAssertEqual(after, before)
        let memberState = await f.cell.admit(context: ConnectContext(source: nil, target: f.cell, identity: f.member))
        let outsiderState = await f.cell.admit(context: ConnectContext(source: nil, target: f.cell, identity: outsider))
        XCTAssertEqual(memberState, .connected)
        XCTAssertEqual(outsiderState, .signContract)
    }

    func testRejectedFactDoesNotExposeProofOrLookupOutcome() async throws {
        let f = try await fixture()
        let previous = CellBase.securityEventSink
        let sink = InMemoryCellSecurityEventSink()
        CellBase.securityEventSink = sink
        defer { CellBase.securityEventSink = previous }
        let forged = f.member.publicIdentitySnapshot()
        forged.identityVault = RecordingVault()
        for (presenter, unavailable) in [(forged, false), (f.member, false), (f.member, true)] {
            await f.cell.facts.update(nil, unavailable: unavailable)
            await sink.clear()
            let state = try await admit(f, as: presenter)
            XCTAssertEqual(state, .rejected)
            let events = await sink.snapshot().filter { $0.resource.identifier == f.cell.uuid }
            XCTAssertEqual(events.count, 1)
            let event = try XCTUnwrap(events.first)
            XCTAssertEqual(event.kind, .contractRejected)
            XCTAssertEqual(event.reasonCode, "contract_admission_rejected")
            XCTAssertEqual(event.userMessage, "Contract admission was rejected.")
            XCTAssertTrue(event.metadata.isEmpty)
        }
        let calls = await f.cell.facts.calls
        XCTAssertEqual(calls, 2)
    }

    private final class PublicFeed: GeneralCell {
        override func validateCellSpecificAccess(_ requestedAccess: String, at keypath: String,
                                                 for identity: Identity) async -> Bool {
            keypath == "feed" && requestedAccess == "r---"
        }
    }

    func testAdmissionEventsReachOnlyProvenSubjectAndOwner() async throws {
        let f = try await fixture()
        await f.cell.facts.update(nil)
        let owner = await identity("source owner")
        let source = await PublicFeed(owner: owner)
        source.agreementTemplate.conditions = []
        source.agreementTemplate.grants = [Grant(keypath: "feed", permission: "r---"),
                                           Grant(keypath: "target", permission: "-w--")]
        let observer = await identity("observer")
        for reader in [observer, f.member] {
            let request = try source.agreementTemplate.publicDescriptorSnapshot()
            let state = await source.addAgreement(request, for: reader, authorizedBy: owner)
            XCTAssertEqual(state, .signed)
        }

        // A normal marker drains each ordered subscription after the private
        // events. No timeout-based inference of absence.
        let marker = expectation(description: "ordinary event on all feeds")
        marker.expectedFulfillmentCount = 6
        let challenges = expectation(description: "owner and subject see challenge")
        challenges.expectedFulfillmentCount = 2
        let rejections = expectation(description: "owner and subject see rejection")
        rejections.expectedFulfillmentCount = 2
        var subscriptions: [AnyCancellable] = []
        defer { subscriptions.forEach { $0.cancel() } }
        func observe(_ feed: AnyPublisher<FlowElement, Error>, privateAccess: Bool) {
            subscriptions.append(feed.sink(receiveCompletion: { _ in XCTFail("Feed closed") }, receiveValue: { event in
                if event.title == "marker" { marker.fulfill(); return }
                guard privateAccess else { return XCTFail("Private event on shared feed: \(event.topic)") }
                if event.topic == "connect.rejected" { rejections.fulfill() }
                if event.topic == "connect.challenge" {
                    guard case let .object(payload) = event.content,
                          case let .connectContext(context)? = payload["context"],
                          case .reference = context.sourceRepresentation,
                          case .reference = context.targetRepresentation,
                          case let .agreementPayload(template)? = payload["agreement"] else {
                        return XCTFail("Expected reference-only admission metadata")
                    }
                    XCTAssertEqual(context.identity?.uuid, f.member.uuid)
                    XCTAssertNil(context.identity?.identityVault)
                    XCTAssertNil(template.owner.identityVault)
                    challenges.fulfill()
                }
            }))
        }
        observe(source.getFeedPublisher(), privateAccess: false)
        let forged = f.member.publicIdentitySnapshot()
        forged.identityVault = RecordingVault()
        let replacement = await identity("different key", uuid: f.member.uuid)
        observe(try await source.flow(requester: forged), privateAccess: false)
        observe(try await source.flow(requester: replacement), privateAccess: false)
        observe(try await source.flow(requester: observer), privateAccess: false)
        observe(try await source.flow(requester: f.member), privateAccess: true)
        observe(try await source.flow(requester: owner), privateAccess: true)
        let rejected = try await source.attach(emitter: f.cell, label: "target", requester: f.member)
        XCTAssertEqual(rejected, .signContract)
        let denied = try await source.consumeConnectResponseForIdentity(connectState: .denied, label: "target",
                                                                       identity: f.member, emitCell: f.cell)
        XCTAssertEqual(denied, .denied)
        source.pushFlowElement(FlowElement(title: "marker", content: .string("end"), properties: nil), requester: owner)
        await fulfillment(of: [marker, challenges, rejections], timeout: 3)
    }

    func testOwnerSelectionRejectsUnknownNamesAndPreservesOtherConditions() async throws {
        let f = try await fixture()
        let state = try await admit(f)
        XCTAssertEqual(state, .signed)
        for requester in [f.member, f.owner.publicIdentitySnapshot()] {
            do {
                _ = try await f.cell.admissionFacts(requester: requester)
                XCTFail("Read selection without owner proof")
            } catch AdmissionFactError.ownerProofRequired { }
            do {
                try await f.cell.setAdmissionFacts([], requester: requester)
                XCTFail("Changed selection without owner proof")
            } catch AdmissionFactError.ownerProofRequired { }
        }
        let get = try await f.cell.get(keypath: "admission.selection", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: get), "denied")
        let set = try await f.cell.set(keypath: "admission.selection", value: .list([]), requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: set), "denied")
        do {
            try await f.cell.setAdmissionFacts(["friend", "target.other"], requester: f.owner)
            XCTFail("Accepted unregistered fact")
        } catch AdmissionFactError.unknownFact { }
        let unchanged = try await f.cell.admissionFacts(requester: f.owner)
        XCTAssertEqual(unchanged, ["friend"])

        let grant = GrantCondition(requestedGrant: "identity.example", requestedPermission: "r---")
        let claim = ProvedClaimCondition(name: "conference", statement: "pass == true",
                                        requiredCredentialType: "Pass", subjectClaimPath: "pass")
        let template = f.cell.agreementTemplate
        template.conditions = [grant, claim]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let original = try encoder.encode(template)
        try await f.cell.setAdmissionFacts(["friend", "friend"], requester: f.owner)
        XCTAssertEqual(template.conditions.count, 3)
        XCTAssertEqual(f.cell.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        try await f.cell.setAdmissionFacts([], requester: f.owner)
        XCTAssertEqual(try encoder.encode(template), original)
        XCTAssertEqual(f.cell.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        f.cell.agreementAdmissionPolicy = .ownerApprovalRequired
        try await f.cell.setAdmissionFacts([], requester: f.owner)
        XCTAssertEqual(f.cell.agreementAdmissionPolicy, .ownerApprovalRequired)
        template.conditions = [grant]
        try await f.cell.setAdmissionFacts(["friend"], requester: f.owner)
        try await f.cell.setAdmissionFacts([], requester: f.owner)
        XCTAssertEqual(f.cell.agreementAdmissionPolicy, .ownerApprovalRequired)
        template.conditions = []
        let rejected = try await admit(f)
        XCTAssertEqual(rejected, .rejected)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        let approved = await f.cell.addAgreement(template, for: f.member, authorizedBy: f.owner)
        XCTAssertEqual(approved, .signed)
        let written = try await f.cell.set(keypath: "text", value: .string("approved"), requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: written), "approved")
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "approved")
    }

    func testOpenGrantsAndPublishedReadStillEnforceSelectedFacts() async throws {
        for policy in [AgreementAdmissionPolicy.ownerApprovalRequired, .ownerPublishedRead] {
            let f = try await fixture()
            f.cell.agreementAdmissionPolicy = policy
            if policy == .ownerPublishedRead {
                try await f.cell.setAdmissionFacts(["friend"], requester: f.owner)
                XCTAssertEqual(f.cell.agreementAdmissionPolicy, .ownerPublishedRead)
            }
            func exerciseRead(_ allowed: Bool) async throws {
                try await assertDenied(f.cell, f.member, write: true)
                if policy == .ownerPublishedRead {
                    do {
                        let feed = try await f.cell.flow(requester: f.member)
                        guard allowed else { return XCTFail("Opened feed without admission") }
                        let delivered = expectation(description: "published read")
                        let subscription = feed.sink(receiveCompletion: { _ in }, receiveValue: {
                            XCTAssertEqual($0.title, "published")
                            delivered.fulfill()
                        })
                        defer { subscription.cancel() }
                        f.cell.pushFlowElement(FlowElement(title: "published", content: .string("event"),
                                                           properties: nil), requester: f.owner)
                        await fulfillment(of: [delivered], timeout: 3)
                    } catch StreamState.denied { XCTAssertFalse(allowed) }
                } else if allowed {
                    let value = try await f.cell.get(keypath: "text", requester: f.member)
                    XCTAssertEqual(ExploreContract.string(from: value), "initial")
                } else {
                    try await assertDenied(f.cell, f.member)
                }
            }
            let read = try f.cell.agreementTemplate.publicDescriptorSnapshot()
            read.grants = [Grant(keypath: policy == .ownerPublishedRead ? "feed" : "text", permission: "r---")]
            let mixed = try read.publicDescriptorSnapshot()
            mixed.addGrant("-w--", for: "text")
            let mixedState = await f.cell.addAgreement(mixed, for: f.member)
            XCTAssertEqual(mixedState, .rejected)
            try await exerciseRead(false)
            await f.cell.facts.update(nil)
            let negative = await f.cell.addAgreement(read, for: f.member)
            XCTAssertEqual(negative, .rejected)
            try await exerciseRead(false)
            await f.cell.facts.update(nil, unavailable: true)
            let missing = await f.cell.addAgreement(read, for: f.member)
            XCTAssertEqual(missing, .rejected)
            try await exerciseRead(false)
            await f.cell.facts.update(f.member)
            let accepted = await f.cell.addAgreement(read, for: f.member)
            XCTAssertEqual(accepted, .signed)
            try await exerciseRead(true)
            try await f.cell.setAdmissionFacts([], requester: f.owner)
            XCTAssertEqual(f.cell.agreementAdmissionPolicy, policy)
            read.conditions = []
            let open = await f.cell.addAgreement(read, for: f.member)
            XCTAssertEqual(open, .signed)
            try await exerciseRead(true)
        }
    }

    func testFalseFactEndsReadsWritesAndActiveFeedUntilNewAgreement() async throws {
        let f = try await fixture()
        let state = try await admit(f)
        XCTAssertEqual(state, .signed)
        let written = try await f.cell.set(keypath: "text", value: .string("before"), requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: written), "before")
        let before = await f.cell.currentAuthorizationSnapshot()
        let old = try XCTUnwrap(before.contracts.first)
        let delivered = expectation(description: "live subscription")
        let denied = expectation(description: "subscription denied on revocation")
        let publisher = try await f.cell.flow(requester: f.member)
        let subscription = publisher.sink(receiveCompletion: { completion in
            guard case let .failure(error) = completion else { return XCTFail("Expected denial") }
            XCTAssertEqual(error as? StreamState, .denied)
            denied.fulfill()
        }, receiveValue: { element in
            XCTAssertEqual(element.title, "before")
            delivered.fulfill()
        })
        defer { subscription.cancel() }
        f.cell.pushFlowElement(FlowElement(title: "before", content: .string("one"), properties: nil), requester: f.owner)
        await fulfillment(of: [delivered], timeout: 3)

        await f.cell.facts.update(nil)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        await fulfillment(of: [denied], timeout: 3)
        let revoked = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(revoked.contracts.isEmpty)
        XCTAssertTrue(revoked.members.isEmpty)
        let scope = try XCTUnwrap(AdmissionFactScope(f.member, path: "target.admission.friend"))
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(revoked.factCutoffs[scope]), old.issuedAt)
        XCTAssertNil(revoked.revokedBefore[f.member.uuid])
        await f.cell.facts.update(f.member)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        do {
            _ = try await f.cell.flow(requester: f.member)
            XCTFail("Reopened a revoked feed")
        } catch StreamState.denied { }
        XCTAssertEqual(f.cell.text, "before")
        let renewed = try await admit(f)
        XCTAssertEqual(renewed, .signed)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "before")
        let updated = try await f.cell.set(keypath: "text", value: .string("after"), requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: updated), "after")
    }

    func testUnresolvedFactDeniesWithoutRevoking() async throws {
        let f = try await fixture()
        let state = try await admit(f)
        XCTAssertEqual(state, .signed)
        let before = await f.cell.currentAuthorizationSnapshot()
        await f.cell.facts.update(nil, unavailable: true)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        await f.cell.facts.update(f.member)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
        let after = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(after.contracts.first?.uuid, before.contracts.first?.uuid)
        XCTAssertNil(after.revokedBefore[f.member.uuid])
    }

    func testExternalSignatureRequiresLivePresenterBeforeSnapshotAndRejectsReplay() async throws {
        let previousVault = CellBase.defaultIdentityVault
        CellBase.defaultIdentityVault = EphemeralIdentityVault()
        defer { CellBase.defaultIdentityVault = previousVault }
        let f = try await fixture(publicOwner: true)
        XCTAssertNil(f.cell.owner.identityVault)
        let request = try f.cell.agreementTemplate.publicDescriptorSnapshot()
        request.state = .signed
        request.signatories = [f.owner.publicIdentitySnapshot(), f.member.publicIdentitySnapshot()]
        let signed = try await Contract.signed(agreement: request, issuer: f.owner,
            subject: f.member.publicIdentitySnapshot(), domain: f.cell.identityDomain, targetCellUUID: f.cell.uuid)
        let wire = try JSONDecoder().decode(Contract.self, from: JSONEncoder().encode(signed))
        let valid = await wire.verifyCryptographicSignature()
        XCTAssertTrue(valid)
        let other = await identity("other", uuid: f.member.uuid)
        for presenter in [f.member.publicIdentitySnapshot(), other] {
            let state = await f.cell.acceptExternallySignedAgreement(wire, for: presenter)
            XCTAssertEqual(state, .rejected)
        }
        let calls = await f.cell.facts.calls
        XCTAssertEqual(calls, 0)
        let local = try await admit(f)
        XCTAssertEqual(local, .rejected, "The host has no owner key for local signing")
        await f.cell.facts.update(nil)
        let negative = await f.cell.acceptExternallySignedAgreement(wire, for: f.member)
        XCTAssertEqual(negative, .rejected)
        await f.cell.facts.update(f.member)
        let accepted = await f.cell.acceptExternallySignedAgreement(wire, for: f.member)
        XCTAssertEqual(accepted, .signed)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
        await f.cell.facts.update(nil)
        try await assertDenied(f.cell, f.member, write: true)
        await f.cell.facts.update(f.member)
        let replay = await f.cell.acceptExternallySignedAgreement(wire, for: f.member)
        XCTAssertEqual(replay, .rejected)
        try await assertDenied(f.cell, f.member)
    }
}

// MARK: - T7. Conference agenda

extension GeneralCellAdmissionFactTests {
    private func conferenceCondition() -> ProvedClaimCondition {
        ProvedClaimCondition(name: "conference-attendance",
            statement: "identity.claims.ticket = \"oslo-2026\"",
            requiredCredentialType: "ConferenceTicket", subjectClaimPath: "conference")
    }

    private func configureAgenda(_ f: Fixture) async throws {
        f.cell.agreementTemplate.conditions = [conferenceCondition()]
        try await f.cell.setAdmissionFacts(["friend"], requester: f.owner)
    }

    private func installConferenceTrust(_ resolver: MockCellResolver, reader: Identity, issuer: Identity) async throws {
        let admin = await identity("registry")
        let trusted = await TrustedIssuerCell(owner: admin)
        try await resolver.registerNamedEmitCell(name: "TrustedIssuers", emitCell: trusted,
                                                scope: .scaffoldUnique, identity: reader)
        let context = conferenceCondition().name
        _ = try await trusted.set(keypath: "trustedIssuers.policy.upsert", value: .object([
            "contextId": .string(context),
            "threshold": .float(0.5),
            "maximumCredentialAgeSeconds": .float(86_400),
            "requireRevocationCheck": .bool(true),
            "requireSubjectBinding": .bool(true),
            "requireIndependentSources": .integer(0),
            "acceptedDidMethods": .list([.string("did:key")]),
            "claimSchema": .object([
                "credentialType": .string("ConferenceTicket"),
                "subjectPath": .string("credentialSubject.conference"),
                "operator": .string("=="),
                "expectedValue": .string("oslo-2026")
            ])
        ]), requester: admin)
        _ = try await trusted.set(keypath: "trustedIssuers.issuer.upsert", value: .object([
            "issuerId": .string(try issuer.did()),
            "displayName": .string("Conference organizer"),
            "issuerKind": .string("institution"),
            "baseWeight": .float(0.9),
            "contexts": .list([.string(context)])
        ]), requester: admin)
    }

    private func mirrorStatus(of issuer: Identity, sequence: Int, revoked: [String]) async throws {
        var list = OrganizationRoleStatusList(organizationAnchorID: issuer.uuid, issuerDID: try issuer.did(),
            sequence: sequence, issuedAt: IdentityLinkProtocolService.iso8601(Date()), revokedCredentialIDs: revoked)
        list.signature = try await SoftwareOrganizationKeyCustodian(identity: issuer).sign(list.canonicalPayloadData())
        try await CredentialStatusRegistry.shared.accept(list)
    }

    func testAgendaRequiresFriendAndLiveTrustedConferenceTicket() async throws {
        let previousResolver = CellBase.defaultCellResolver
        let previousVault = CellBase.defaultIdentityVault
        defer {
            CellBase.defaultCellResolver = previousResolver
            CellBase.defaultIdentityVault = previousVault
        }
        addTeardownBlock { await CredentialStatusRegistry.shared.clear() }
        let resolver = MockCellResolver()
        CellBase.defaultCellResolver = resolver
        CellBase.defaultIdentityVault = EphemeralIdentityVault()
        let f = try await fixture()
        try await configureAgenda(f)
        let issuer = await Curve25519TestIdentityVault().makeIdentity(displayName: "organizer")
        let other = await Curve25519TestIdentityVault().makeIdentity(displayName: "untrusted")
        let anchor = TestEmitCell(owner: f.member, uuid: UUID().uuidString)
        try await resolver.registerNamedEmitCell(name: "EntityAnchor", emitCell: anchor,
                                                scope: .identityUnique, identity: f.member)
        try await installConferenceTrust(resolver, reader: f.member, issuer: issuer)
        try await mirrorStatus(of: issuer, sequence: 1, revoked: [])
        try await mirrorStatus(of: other, sequence: 1, revoked: [])

        func present(_ signer: Identity, _ subject: Identity, conference: String = "oslo-2026") async throws -> VCClaim {
            var claim = try await VCClaim(type: "ConferenceTicket", issuerIdentity: signer, subjectIdentity: subject,
                                          credentialSubject: ["conference": .string(conference)])
            try await claim.generateProof(issuerIdentity: signer)
            let valid = try await claim.verify()
            XCTAssertTrue(valid)
            _ = try await anchor.set(keypath: "claims.ticket", value: .verifiableCredential(claim), requester: f.member)
            return claim
        }

        func expectRejection(_ reason: String) async throws {
            let state = try await admit(f)
            XCTAssertEqual(state, .rejected, reason)
            try await assertDenied(f.cell, f.member)
        }

        try await expectRejection("friend without a ticket")
        _ = try await present(issuer, f.owner)
        try await expectRejection("ticket for a different subject")
        _ = try await present(issuer, f.member, conference: "bergen-2026")
        try await expectRejection("different conference")
        _ = try await present(other, f.member)
        try await expectRejection("untrusted issuer with a valid signature and status")
        let ticket = try await present(issuer, f.member)
        await f.cell.facts.update(nil)
        try await expectRejection("participant without friendship")

        await f.cell.facts.update(f.member)
        let accepted = try await admit(f)
        XCTAssertEqual(accepted, .signed)
        let initial = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: initial), "initial")

        let written = try await f.cell.set(keypath: "text", value: .string("agenda"), requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: written), "agenda")
        _ = try await f.cell.flow(requester: f.member)

        // D4. Same reader, ticket and facts. The host has only the owner's
        // public descriptor, so local signing requires the live owner.
        let hosted = Fixture(owner: f.owner, member: f.member, cell: await Probe(owner: f.owner.publicIdentitySnapshot()))
        try await configureAgenda(hosted)
        await hosted.cell.facts.update(f.member)
        XCTAssertNil(hosted.cell.owner.identityVault)
        let previousSink = CellBase.securityEventSink
        let sink = InMemoryCellSecurityEventSink()
        CellBase.securityEventSink = sink
        defer { CellBase.securityEventSink = previousSink }
        let unavailable = try await admit(hosted)
        XCTAssertEqual(unavailable, .rejected)
        let events = await sink.snapshot()
        XCTAssertTrue(events.contains {
            $0.resource.identifier == hosted.cell.uuid && $0.reasonCode == "contract_signing_failed"
        })
        try await assertDenied(hosted.cell, f.member)
        let request = try hosted.cell.agreementTemplate.publicDescriptorSnapshot()
        let approved = await hosted.cell.addAgreement(request, for: f.member, authorizedBy: f.owner)
        XCTAssertEqual(approved, .signed)
        let hostedRead = try await hosted.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: hostedRead), "initial")

        await f.cell.facts.update(nil)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        do {
            _ = try await f.cell.flow(requester: f.member)
            XCTFail("Agenda feed remained accessible after friendship ended")
        } catch StreamState.denied { }
        let removed = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(removed.contracts.isEmpty)
        await f.cell.facts.update(f.member)
        try await assertDenied(f.cell, f.member)
        let renewed = try await admit(f)
        XCTAssertEqual(renewed, .signed)
        let renewedRead = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: renewedRead), "agenda")

        // Empty selection leaves the independent ticket condition in force.
        try await hosted.cell.setAdmissionFacts([], requester: hosted.owner)
        XCTAssertEqual(hosted.cell.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        await hosted.cell.facts.update(nil)
        let ticketOnly = try hosted.cell.agreementTemplate.publicDescriptorSnapshot()
        let ticketAdmission = await hosted.cell.addAgreement(ticketOnly, for: hosted.member, authorizedBy: hosted.owner)
        XCTAssertEqual(ticketAdmission, .signed)
        let ticketRead = try await hosted.cell.get(keypath: "text", requester: hosted.member)
        XCTAssertEqual(ExploreContract.string(from: ticketRead), "initial")

        let ticketFeed = try await subscribeUntilDenied(f)
        defer { ticketFeed.subscription.cancel() }
        try await mirrorStatus(of: issuer, sequence: 2, revoked: [ticket.id])
        let status = await CredentialStatusRegistry.shared.status(issuerDID: try issuer.did(), credentialID: ticket.id)
        XCTAssertEqual(status, .revoked)
        try await assertDenied(hosted.cell, hosted.member)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        XCTAssertEqual(f.cell.text, "agenda")
        f.cell.pushFlowElement(FlowElement(title: "blocked", content: .string("private"), properties: nil), requester: f.owner)
        await fulfillment(of: [ticketFeed.denied], timeout: 3)
        try await expectRejection("revoked ticket")
    }
}

// MARK: - T8. Restore with and without the selected runtime binding

extension GeneralCellAdmissionFactTests {
    func testRestoredAdmissionPreservesTemplatePolicyAndSelection() async throws {
        let f = try await fixture()
        let previousVault = CellBase.defaultIdentityVault
        CellBase.defaultIdentityVault = f.owner.identityVault
        defer { CellBase.defaultIdentityVault = previousVault }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let template = try encoder.encode(f.cell.agreementTemplate)
        let restored = try JSONDecoder().decode(Probe.self, from: encoder.encode(f.cell))
        let selected = try await restored.admissionFacts(requester: f.owner)
        XCTAssertEqual(selected, ["friend"])
        XCTAssertEqual(restored.agreementAdmissionPolicy, .automaticWhenConditionsMet)
        XCTAssertEqual(try encoder.encode(restored.agreementTemplate), template)
        let request = try restored.agreementTemplate.publicDescriptorSnapshot()
        let absent = await restored.addAgreement(request, for: f.member)
        XCTAssertEqual(absent, .rejected)
        await restored.facts.update(f.member)
        let accepted = await restored.addAgreement(request, for: f.member)
        XCTAssertEqual(accepted, .signed)
        let read = try await restored.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    func testRestoredUnregisteredFactDeniesExistingAndNewAgreements() async throws {
        let f = try await fixture()
        try await f.cell.setAdmissionFacts(["friend", "colleague"], requester: f.owner)
        let signed = try await admit(f)
        XCTAssertEqual(signed, .signed)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")

        let restored = try JSONDecoder().decode(Probe.self, from: JSONEncoder().encode(f.cell))
        await restored.facts.update(f.member)
        let registered = try await restored.admissionFacts(requester: f.owner)
        XCTAssertEqual(registered, ["friend"])
        XCTAssertEqual(restored.agreementTemplate.conditions.count, 2)
        let snapshot = await restored.currentAuthorizationSnapshot()
        XCTAssertEqual(snapshot.contracts.count, 1)
        try await assertDenied(restored, f.member)
        // Supply the owner so a missing signing key cannot explain rejection.
        let request = try restored.agreementTemplate.publicDescriptorSnapshot()
        let rejected = await restored.addAgreement(request, for: f.member, authorizedBy: f.owner)
        XCTAssertEqual(rejected, .rejected)
        try await restored.setAdmissionFacts(["friend"], requester: f.owner)
        XCTAssertEqual(restored.agreementTemplate.conditions.count, 2)
        try await assertDenied(restored, f.member)
    }
}

// MARK: - T9. Interleave at the actual fact lookup

extension GeneralCellAdmissionFactTests {
    func testSelectionChangeDuringEvaluationRejectsStaleAdmission() async throws {
        for external in [false, true] {
            let f = try await fixture(publicOwner: external)
            let request = try f.cell.agreementTemplate.publicDescriptorSnapshot()
            let presented: Contract?
            if external {
                request.state = .signed
                request.signatories = [f.owner.publicIdentitySnapshot(), f.member.publicIdentitySnapshot()]
                presented = try await Contract.signed(agreement: request, issuer: f.owner,
                    subject: f.member.publicIdentitySnapshot(), domain: f.cell.identityDomain, targetCellUUID: f.cell.uuid)
            } else {
                presented = nil
            }
            let entered = expectation(description: "evaluating original selection")
            await f.cell.facts.pauseEvaluations(notifying: entered)
            let pending = Task {
                if let presented {
                    return await f.cell.acceptExternallySignedAgreement(presented, for: f.member)
                }
                return await f.cell.addAgreement(request, for: f.member)
            }
            await fulfillment(of: [entered], timeout: 3)
            do {
                try await f.cell.setAdmissionFacts(["colleague"], requester: f.owner)
                if external {
                    // Even a change back to equivalent wire conditions is a new revision.
                    try await f.cell.setAdmissionFacts(["friend"], requester: f.owner)
                }
            } catch {
                await f.cell.facts.releaseEvaluations()
                _ = await pending.value
                throw error
            }
            await f.cell.facts.releaseEvaluations()
            let result = await pending.value
            XCTAssertEqual(result, .rejected)
            let snapshot = await f.cell.currentAuthorizationSnapshot()
            XCTAssertTrue(snapshot.contracts.isEmpty)
            XCTAssertTrue(snapshot.members.isEmpty)
            try await assertDenied(f.cell, f.member)
        }
    }

    func testConcurrentFirstAdmissionsLeaveOneValidContract() async throws {
        let f = try await fixture()
        let first = try f.cell.agreementTemplate.publicDescriptorSnapshot()
        let second = try f.cell.agreementTemplate.publicDescriptorSnapshot()
        let entered = expectation(description: "both requests evaluating before either signs")
        entered.expectedFulfillmentCount = 2
        await f.cell.facts.pauseEvaluations(notifying: entered)
        async let one = f.cell.addAgreement(first, for: f.member)
        async let two = f.cell.addAgreement(second, for: f.member)
        await fulfillment(of: [entered], timeout: 3)
        let before = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(before.contracts.isEmpty)
        await f.cell.facts.releaseEvaluations()
        let (firstState, secondState) = await (one, two)
        XCTAssertTrue(firstState == .signed || secondState == .signed)
        let after = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(after.members.map(\.uuid), [f.member.uuid])
        XCTAssertEqual(after.contracts.count, 1)
        let contract = try XCTUnwrap(after.contracts.first)
        let valid = await contract.verifyAuthorizationBinding(expectedIssuer: f.owner, expectedSubject: f.member,
                                                              expectedDomain: f.cell.identityDomain)
        XCTAssertTrue(valid)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }
}

// MARK: - T10. Portable typed conditions

extension GeneralCellAdmissionFactTests {
    private typealias WireObject = [String: Any]

    private func sortedJSON(_ value: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
    }

    private func encodedConditions(_ template: Agreement) throws -> Data {
        let encoded = try JSONEncoder().encode(template)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? WireObject)
        var rows = try XCTUnwrap(root["conditions"] as? [WireObject])
        for index in rows.indices {
            var condition = try XCTUnwrap(rows[index]["condition"] as? WireObject)
            // Only per-instance UUIDs vary. Keep every other field and array order.
            let uuid = try XCTUnwrap(condition["uuid"] as? String)
            XCTAssertNotNil(UUID(uuidString: uuid))
            condition["uuid"] = "00000000-0000-0000-0000-00000000000\(index + 1)"
            rows[index]["condition"] = condition
        }
        return try sortedJSON(rows)
    }

    func testAdmissionConditionWireTemplatesAndMismatches() async throws {
        let data = TestFixtures.loadJSON(named: "admission_fact_conditions_v1.json")
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? WireObject)
        XCTAssertEqual(root["version"] as? Int, 1)
        let templates = try XCTUnwrap(root["templates"] as? [String: [WireObject]])
        XCTAssertEqual(templates.keys.sorted(), ["factAndClaim", "oneFact", "twoFacts"])
        let f = try await fixture()
        let template = f.cell.agreementTemplate
        XCTAssertEqual(try encodedConditions(template), try sortedJSON(XCTUnwrap(templates["oneFact"])))
        try await configureAgenda(f)
        XCTAssertEqual(try encodedConditions(template), try sortedJSON(XCTUnwrap(templates["factAndClaim"])))
        template.conditions = []
        try await f.cell.setAdmissionFacts(["friend", "colleague"], requester: f.owner)
        let twoFacts = try XCTUnwrap(templates["twoFacts"])
        XCTAssertEqual(try encodedConditions(template), try sortedJSON(twoFacts))

        func submit(_ rows: [WireObject]) async throws -> AgreementState {
            let request = try template.publicDescriptorSnapshot()
            request.conditions = try JSONDecoder().decode([TypedCondition].self, from: sortedJSON(rows)).map(\.condition)
            return await f.cell.addAgreement(request, for: f.member)
        }

        let previousSink = CellBase.securityEventSink
        let sink = InMemoryCellSecurityEventSink()
        CellBase.securityEventSink = sink
        defer { CellBase.securityEventSink = previousSink }
        let deviations = try XCTUnwrap(root["deviations"] as? [WireObject])
        XCTAssertEqual(deviations.compactMap { $0["id"] as? String }.sorted(),
                       ["changedConditionType", "changedValue", "changedValueType", "removed", "reordered"])
        for deviation in deviations {
            let id = try XCTUnwrap(deviation["id"] as? String)
            XCTAssertEqual(deviation["template"] as? String, "twoFacts", id)
            XCTAssertEqual(deviation["matchesTemplate"] as? Bool, false, id)
            let rows = try XCTUnwrap(deviation["conditions"] as? [WireObject])
            await sink.clear()
            let state = try await submit(rows)
            XCTAssertEqual(state, .rejected, id)
            let events = await sink.snapshot()
            XCTAssertTrue(events.contains {
                $0.resource.identifier == f.cell.uuid && $0.reasonCode == "contract_request_outside_template"
            }, id)
        }
        let calls = await f.cell.facts.calls
        XCTAssertEqual(calls, 0)
        let accepted = try await submit(twoFacts)
        XCTAssertEqual(accepted, .signed)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }
}

extension GeneralCellAdmissionFactTests {
    private func subscribeUntilDenied(_ f: Fixture) async throws -> (subscription: AnyCancellable, denied: XCTestExpectation) {
        let denied = expectation(description: "active feed denied")
        let publisher = try await f.cell.flow(requester: f.member)
        let subscription = publisher.sink(receiveCompletion: { completion in
            guard case let .failure(error) = completion else { return XCTFail("Expected denial") }
            XCTAssertEqual(error as? StreamState, .denied)
            denied.fulfill()
        }, receiveValue: { _ in XCTFail("Delivered after loss") })
        return (subscription, denied)
    }

    func testLapseRequiresHandleForThisInstanceAndFact() async throws {
        let f = try await fixture()
        let other = try await fixture()
        other.cell.uuid = f.cell.uuid
        let signed = try await admit(f)
        XCTAssertEqual(signed, .signed)
        let before = await f.cell.currentAuthorizationSnapshot()
        let subject = f.member.publicIdentitySnapshot()
        // A direct call without a handle is unrepresentable. Neither the public
        // condition nor a write to its path carries reporting authority.
        do {
            _ = try await f.cell.set(keypath: "admission.friend", value: .bool(false), requester: f.owner)
            XCTFail("Wrote a fact without its handle")
        } catch GeneralCell.KeyValueErrors.notFound { }
        let foreign = try XCTUnwrap(other.cell.registered)
        let wrongFact = try XCTUnwrap(f.cell.colleague)
        await f.cell.withAdmissionFactChanges { report in
            report("friend", subject, foreign)
            report("friend", subject, wrongFact)
        }
        let after = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(after.revision, before.revision)
        XCTAssertEqual(after.contracts.map(\.uuid), before.contracts.map(\.uuid))
        XCTAssertEqual(after.members.map(\.uuid), [subject.uuid])
        XCTAssertTrue(after.factCutoffs.isEmpty)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    func testReadmissionWhileLapseNotificationIsSuspendedKeepsReplacement() async throws {
        let f = try await fixture()
        let first = try await admit(f)
        XCTAssertEqual(first, .signed)
        let before = await f.cell.currentAuthorizationSnapshot()
        let old = try XCTUnwrap(before.contracts.first)
        let removed = expectation(description: "removal committed before notification")
        let gate = AsyncStream<Void>.makeStream()
        f.cell.afterRemoval = {
            removed.fulfill()
            for await _ in gate.stream { break }
        }
        let lapse = Task { try await f.cell.changeFriend(f.member, active: false) }
        defer { gate.continuation.finish() }
        await fulfillment(of: [removed], timeout: 3)
        let during = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(during.contracts.isEmpty)
        XCTAssertGreaterThan(during.revision, before.revision)
        try await f.cell.changeFriend(f.member, active: true)
        let renewed = try await admit(f)
        XCTAssertEqual(renewed, .signed)
        let installed = await f.cell.currentAuthorizationSnapshot()
        let replacement = try XCTUnwrap(installed.contracts.first)
        XCTAssertNotEqual(replacement.uuid, old.uuid)
        gate.continuation.finish()
        try await lapse.value
        let after = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(after.revision, installed.revision)
        XCTAssertEqual(after.contracts.map(\.uuid), [replacement.uuid])
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    func testDelayedFalseReadDuringLapseCannotEndReplacement() async throws {
        let f = try await fixture()
        let first = try await admit(f)
        XCTAssertEqual(first, .signed)
        try await f.cell.changeFriend(f.member, active: false)
        let read = expectation(description: "negative read before return")
        let gate = AsyncStream<Void>.makeStream()
        f.cell.afterInactiveRead = {
            read.fulfill()
            for await _ in gate.stream { break }
        }
        let request = try f.cell.agreementTemplate.publicDescriptorSnapshot()
        let pending = Task { await f.cell.addAgreement(request, for: f.member) }
        defer { gate.continuation.finish() }
        await fulfillment(of: [read], timeout: 3)
        try await f.cell.changeFriend(f.member, active: true)
        let renewed = try await admit(f)
        XCTAssertEqual(renewed, .signed)
        let installed = await f.cell.currentAuthorizationSnapshot()
        let replacement = try XCTUnwrap(installed.contracts.first)
        gate.continuation.finish()
        let rejected = await pending.value
        XCTAssertEqual(rejected, .rejected)
        let after = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(after.revision, installed.revision)
        XCTAssertEqual(after.contracts.map(\.uuid), [replacement.uuid])
    }

    func testReportedLapseAndReturnBeforeAnyAccess() async throws {
        let f = try await fixture()
        let signed = try await admit(f)
        XCTAssertEqual(signed, .signed)
        try await f.cell.changeFriend(f.member.publicIdentitySnapshot(), active: false)
        try await f.cell.changeFriend(f.member, active: true)
        try await assertDenied(f.cell, f.member)
        try await assertDenied(f.cell, f.member, write: true)
        let renewed = try await admit(f)
        XCTAssertEqual(renewed, .signed)
        let read = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: read), "initial")
    }

    func testActiveFeedDetectsLapseBeforeReadOrWrite() async throws {
        let f = try await fixture()
        let signed = try await admit(f)
        XCTAssertEqual(signed, .signed)
        let feed = try await subscribeUntilDenied(f)
        defer { feed.subscription.cancel() }
        await f.cell.facts.update(nil)
        f.cell.pushFlowElement(FlowElement(title: "blocked", content: .string("private"), properties: nil), requester: f.owner)
        await fulfillment(of: [feed.denied], timeout: 3)
        await f.cell.facts.update(f.member)
        try await assertDenied(f.cell, f.member)
        let snapshot = await f.cell.currentAuthorizationSnapshot()
        XCTAssertTrue(snapshot.contracts.isEmpty)
    }

    func testNegativeReadmissionEndsOldLocalAndExternalContracts() async throws {
        for external in [false, true] {
            let f = try await fixture(publicOwner: external)
            let request = try f.cell.agreementTemplate.publicDescriptorSnapshot()
            request.state = .signed
            request.signatories = [f.owner.publicIdentitySnapshot(), f.member.publicIdentitySnapshot()]
            let wire = try await Contract.signed(agreement: request, issuer: f.owner,
                subject: f.member.publicIdentitySnapshot(), domain: f.cell.identityDomain, targetCellUUID: f.cell.uuid)
            func apply() async throws -> AgreementState {
                if external { return await f.cell.acceptExternallySignedAgreement(wire, for: f.member) }
                return try await admit(f)
            }
            let signed = try await apply()
            XCTAssertEqual(signed, .signed)
            await f.cell.facts.update(nil)
            let rejected = try await apply()
            XCTAssertEqual(rejected, .rejected)
            await f.cell.facts.update(f.member)
            try await assertDenied(f.cell, f.member)
            let restored = try JSONDecoder().decode(Probe.self, from: JSONEncoder().encode(f.cell))
            await restored.facts.update(f.member)
            let replay = await restored.acceptExternallySignedAgreement(wire, for: f.member)
            XCTAssertEqual(replay, .rejected)
            try await assertDenied(restored, f.member)
        }
    }

    func testFactLapseDoesNotChallengeAnotherFeedWithSameUUIDAndDifferentKey() async throws {
        for reported in [true, false] {
            let f = try await fixture()
            let second = await identity("independent reader", uuid: f.member.uuid)
            XCTAssertNotEqual(second.signingPublicKeyFingerprint, f.member.signingPublicKeyFingerprint)
            let vault = RecordingVault(signer: try XCTUnwrap(second.identityVault))
            let reader = second.publicIdentitySnapshot()
            reader.identityVault = vault
            f.cell.independentFeedReader = second.publicIdentitySnapshot()

            let state = try await admit(f)
            XCTAssertEqual(state, .signed)
            let first = try await subscribeUntilDenied(f)
            defer { first.subscription.cancel() }
            let marker = FlowElement(title: "marker", content: .object(["payload": .string("after")]), properties: nil)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let expected = try encoder.encode(marker.content)
            let delivered = expectation(description: "independent feed survives, reported=\(reported)")
            let publisher = try await f.cell.flow(requester: reader)
            let subscription = publisher.sink(receiveCompletion: { _ in
                XCTFail("Independent feed closed")
            }, receiveValue: { event in
                XCTAssertEqual(event.id, marker.id)
                XCTAssertEqual(try? encoder.encode(event.content), expected)
                delivered.fulfill()
            })
            defer { subscription.cancel() }
            let before = await vault.challenges.count
            XCTAssertGreaterThan(before, 0)

            if reported {
                try await f.cell.changeFriend(f.member, active: false)
            } else {
                await f.cell.facts.update(nil)
                try await assertDenied(f.cell, f.member)
            }
            await fulfillment(of: [first.denied], timeout: 3)
            // Ordinary delivery requires a fresh proof, so measure before sending.
            let after = await vault.challenges.count
            XCTAssertEqual(after - before, 0, "reported=\(reported)")
            f.cell.pushFlowElement(marker, requester: f.owner)
            await fulfillment(of: [delivered], timeout: 3)
            let afterDelivery = await vault.challenges.count
            XCTAssertGreaterThan(afterDelivery, after)
        }
    }

    func testLapseOnlyRemovesMatchingConditionAndSigningKey() async throws {
        let f = try await fixture()
        let second = await identity("second", uuid: f.member.uuid)
        let first = try await admit(f)
        XCTAssertEqual(first, .signed)
        await f.cell.facts.update(second)
        let other = try await admit(f, as: second)
        XCTAssertEqual(other, .signed)
        await f.cell.facts.update(f.member)
        try await f.cell.setAdmissionFacts(["colleague"], requester: f.owner)
        let independent = try await admit(f)
        XCTAssertEqual(independent, .signed)
        let before = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(before.contracts.count, 3)
        let friend = try XCTUnwrap(f.cell.registered)
        await f.cell.withAdmissionFactChanges { report in report("friend", f.member, friend) }
        let kept = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(kept.contracts.count, 2)
        // Both keys remain installed, but only the colleague grant matches the current template.
        XCTAssertTrue(kept.contracts.contains { $0.subject.referencesSameSigningIdentity(as: second) })
        XCTAssertTrue(kept.contracts.contains { $0.subject.referencesSameSigningIdentity(as: f.member) })
        XCTAssertEqual(kept.members.count, 1)
        XCTAssertTrue(kept.members.first?.referencesSameSigningIdentity(as: f.member) == true)
        let value = try await f.cell.get(keypath: "text", requester: f.member)
        XCTAssertEqual(ExploreContract.string(from: value), "initial")
        let colleague = try XCTUnwrap(f.cell.colleague)
        await f.cell.withAdmissionFactChanges { report in report("colleague", f.member, colleague) }
        let last = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(last.contracts.count, 1)
        XCTAssertTrue(last.contracts.first?.subject.referencesSameSigningIdentity(as: second) == true)
        XCTAssertTrue(last.members.isEmpty)
        try await f.cell.setAdmissionFacts(["friend"], requester: f.owner)
        await f.cell.facts.update(second)
        let reactivated = await f.cell.currentAuthorizationSnapshot()
        XCTAssertEqual(reactivated.members.count, 1)
        XCTAssertTrue(reactivated.members.first?.referencesSameSigningIdentity(as: second) == true)
        let otherValue = try await f.cell.get(keypath: "text", requester: second)
        XCTAssertEqual(ExploreContract.string(from: otherValue), "initial")
    }

    func testExpiredOriginProofNeverReachesFact() async throws {
        let f = try await fixture()
        let start = Date()
        var readings = 0
        f.cell.identityProofClock = {
            readings += 1
            return start.addingTimeInterval(readings == 1 ? 0 : IdentitySigningChallenge.defaultValidity + 1)
        }
        let result = try await admit(f)
        XCTAssertEqual(result, .rejected)
        XCTAssertEqual(readings, 2)
        let calls = await f.cell.facts.calls
        XCTAssertEqual(calls, 0)
    }

    func testChildCannotStealLookupBeforeConsumption() async throws {
        let f = try await fixture()
        let domains = CellBase.enabledDiagnosticLogDomains
        let logger = CellBase.diagnosticLogHandler
        defer {
            CellBase.diagnosticLogHandler = logger
            CellBase.enabledDiagnosticLogDomains = domains
        }
        CellBase.enabledDiagnosticLogDomains.insert(.agreement)
        let attempted = expectation(description: "child attempted exact read before target dispatch")
        CellBase.diagnosticLogHandler = { domain, message in
            guard domain == .agreement, message == "LookupCondition checking target" else { return }
            // This callback is synchronous. Hold the parent at the actual
            // pre-dispatch boundary until the inheriting child has tried.
            let finished = DispatchSemaphore(value: 0)
            Task {
                defer { finished.signal() }
                do {
                    _ = try await f.cell.get(keypath: "admission.friend", requester: f.member)
                    XCTFail("Inherited the parent's single use")
                } catch FlowError.denied { } catch { XCTFail("Unexpected error \(error)") }
            }
            XCTAssertEqual(finished.wait(timeout: .now() + 3), .success)
            attempted.fulfill()
        }
        let signed = try await admit(f)
        await fulfillment(of: [attempted], timeout: 3)
        XCTAssertEqual(signed, .signed)
        let calls = await f.cell.facts.calls
        XCTAssertEqual(calls, 1)
    }

    func testDirectTemplatePolicyOrLapseChangeRejectsPendingAdmission() async throws {
        enum Change: CaseIterable { case edit, replace, policy, lapse }
        for change in Change.allCases {
            let f = try await fixture()
            let template = f.cell.agreementTemplate
            let request = try template.publicDescriptorSnapshot()
            let entered = expectation(description: "waiting for fact")
            await f.cell.facts.pauseEvaluations(notifying: entered)
            let pending = Task { await f.cell.addAgreement(request, for: f.member) }
            await fulfillment(of: [entered], timeout: 3)
            switch change {
            case .edit:
                let conditions = template.conditions
                template.conditions = []
                template.conditions = conditions
            case .replace:
                f.cell.agreementTemplate = request
                f.cell.agreementTemplate = template
            case .policy:
                f.cell.agreementAdmissionPolicy = .ownerApprovalRequired
                f.cell.agreementAdmissionPolicy = .automaticWhenConditionsMet
            case .lapse:
                try await f.cell.changeFriend(f.member, active: false)
                try await f.cell.changeFriend(f.member, active: true)
            }
            await f.cell.facts.releaseEvaluations()
            let result = await pending.value
            XCTAssertEqual(result, .rejected)
            let snapshot = await f.cell.currentAuthorizationSnapshot()
            XCTAssertTrue(snapshot.contracts.isEmpty)
        }
    }

    private final class Peer: BridgeTransportProtocol {
        weak var peer: BridgeDelegateProtocol?
        private let lock = NSLock()
        private var sent: [Command] = []
        var commands: [Command] { lock.withLock { sent } }
        static func new() -> BridgeTransportProtocol { Peer() }
        func setDelegate(_ delegate: BridgeDelegateProtocol) {}
        func setup(_ endpointURL: URL, identity: Identity) async throws {}
        func identityVault(for identity: Identity?) async -> IdentityVaultProtocol { BridgeIdentityVault() }
        func sendData(_ data: Data) async throws {
            let command = try JSONDecoder().decode(BridgeCommand.self, from: data)
            lock.withLock { sent.append(command.command) }
            if command.command == .response {
                try await peer?.consumeResponse(command: command)
            } else {
                try await peer?.consumeCommand(command: command)
            }
        }
    }

    private func withBridge(
        _ f: Fixture, check: (GeneralCell, BridgeBase, Peer, Peer, ConnectState) async throws -> Void
    ) async throws {
        let previous = CellBase.defaultCellResolver
        let previousVault = CellBase.defaultIdentityVault
        defer {
            CellBase.defaultCellResolver = previous
            CellBase.defaultIdentityVault = previousVault
        }
        let resolver = MockCellResolver()
        CellBase.defaultCellResolver = resolver
        CellBase.defaultIdentityVault = f.owner.identityVault
        try await resolver.registerNamedEmitCell(name: "Target", emitCell: f.cell, scope: .template, identity: f.owner)
        let outgoing = Peer(), incoming = Peer()
        let template = try f.cell.agreementTemplate.publicDescriptorSnapshot()
        let client = try await BridgeBase(.init(owner: f.member, contractTemplate: template,
            identityDomain: f.cell.identityDomain, uuid: f.cell.uuid, transport: outgoing, connection: .outbound,
            identityProofScopes: [.init(domain: f.cell.identityDomain, resource: f.cell.uuid)]))
        let server = try await BridgeBase(.init(owner: f.owner, transport: incoming,
            connection: .inbound(publisherUuid: "Target"), inboundPublisherLookupIdentity: f.owner))
        try await client.setTransport(outgoing, connection: .outbound)
        try await server.setTransport(incoming, connection: .inbound(publisherUuid: "Target"))
        outgoing.peer = server
        incoming.peer = client
        for endpoint in [client, server] {
            try await authenticateBridgeFixture(endpoint, principal: f.member)
        }
        let source = await GeneralCell(owner: f.member)
        let state = try await source.attach(emitter: client, label: "remote", requester: f.member)
        defer { withExtendedLifetime(server) {} }
        try await check(source, client, outgoing, incoming, state)
    }

    func testAuthenticatedBridgeAttachDefersFactToTarget() async throws {
        for held in [false, true] {
            let f = try await fixture()
            if !held { await f.cell.facts.update(nil) }
            try await withBridge(f) { _, client, outgoing, incoming, state in
                XCTAssertEqual(state, held ? .connected : .signContract)
                XCTAssertTrue(outgoing.commands.contains(.agreement))
                XCTAssertFalse(outgoing.commands.contains(.get))
                XCTAssertTrue(incoming.commands.contains(.sign))
                let calls = await f.cell.facts.calls
                XCTAssertEqual(calls, 1)
                let privateRead = try await client.get(keypath: "admission.friend", requester: f.member)
                if case .bool = privateRead { XCTFail("Remote get leaked a fact") }
                if held {
                    let value = try await client.get(keypath: "text", requester: f.member)
                    XCTAssertEqual(ExploreContract.string(from: value), "initial")
                } else {
                    try await assertDenied(f.cell, f.member)
                }
            }
        }
    }

    func testBridgeRejectsFalseOrdinaryTargetLookupInAddAgreement() async throws {
        let f = try await fixture()
        f.cell.agreementTemplate.conditions = [LookupCondition(keypath: "target.x", expectedValue: .bool(true))]
        try await withBridge(f) { _, _, outgoing, _, state in
            XCTAssertEqual(state, .signContract)
            XCTAssertTrue(outgoing.commands.contains(.agreement))
            XCTAssertFalse(outgoing.commands.contains(.get))
            XCTAssertEqual(f.cell.ordinaryReads, ["x"])
            let calls = await f.cell.facts.calls
            XCTAssertEqual(calls, 0)
            let snapshot = await f.cell.currentAuthorizationSnapshot()
            XCTAssertTrue(snapshot.contracts.isEmpty)
            try await self.assertDenied(f.cell, f.member)
        }
    }

    func testBridgeChecksSourceUUIDBeforeSendingAgreement() async throws {
        let f = try await fixture()
        let lookup = LookupCondition(keypath: "target.x.$source", expectedValue: .bool(true))
        f.cell.agreementTemplate.conditions = [lookup]
        try await withBridge(f) { source, _, outgoing, _, state in
            XCTAssertEqual(state, .signContract)
            XCTAssertTrue(outgoing.commands.contains(.get))
            XCTAssertFalse(outgoing.commands.contains(.agreement))
            XCTAssertEqual(f.cell.ordinaryReads, ["x." + source.uuid])
            let snapshot = await f.cell.currentAuthorizationSnapshot()
            XCTAssertTrue(snapshot.contracts.isEmpty)
            let targetOnly = await lookup.isMet(context: ConnectContext(source: nil, target: f.cell, identity: f.member))
            XCTAssertEqual(targetOnly, .met)
            XCTAssertEqual(f.cell.ordinaryReads.last, "x.missing source error")
        }
    }
}
