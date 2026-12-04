// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

/// PDD formålsbetingelse i Agreement (CellProtocolDocuments, 2026-12-04).
/// A purpose condition only narrows a Grant; it never grants. Test ids from
/// FORMAALSSPEC §5 are named in each test.
final class PurposeConditionTests: XCTestCase {
    private var previousDebugFlag = false
    private let contact = "purpose://contact.communication"
    private let coordinate = "purpose://digital-work.coordinate"

    override func setUp() {
        previousDebugFlag = CellBase.debugValidateAccessForEverything
        CellBase.debugValidateAccessForEverything = false
    }

    override func tearDown() {
        CellBase.debugValidateAccessForEverything = previousDebugFlag
    }

    // MARK: test.pc.roundtrip, test.pc.fixture, test.pc.old-runtime-fails-closed

    func testPurposeConditionRoundTripsThroughTheAgreementWire() throws {
        let agreement = Agreement(owner: Identity())
        agreement.conditions = [PurposeCondition(allowedPurposeRefs: [coordinate, contact], appliesToKeypaths: ["sendMessage"])]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(agreement)
        let decoded = try JSONDecoder().decode(Agreement.self, from: bytes)
        // Compare canonical JSON, not composite values.
        XCTAssertEqual(try encoder.encode(decoded), bytes)
        let condition = try XCTUnwrap(decoded.purposeConditions.first)
        XCTAssertEqual(condition.allowedPurposeRefs.sorted(), [contact, coordinate])
        XCTAssertEqual(condition.appliesToKeypaths, ["sendMessage"])

        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let typed = try XCTUnwrap((object["conditions"] as? [[String: Any]])?.first)
        XCTAssertEqual(typed["type"] as? String, "purpose")
    }

    func testARuntimeThatDoesNotKnowTheConditionRejectsTheWholeAgreement() throws {
        let agreement = Agreement(owner: Identity())
        agreement.conditions = [PurposeCondition(allowedPurposeRefs: [contact])]
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(agreement)) as? [String: Any])
        var typed = try XCTUnwrap((object["conditions"] as? [[String: Any]])?.first)
        typed["type"] = "purposeV2"
        object["conditions"] = [typed]
        XCTAssertThrowsError(try JSONDecoder().decode(Agreement.self, from: JSONSerialization.data(withJSONObject: object)))
    }

    func testConditionValidityMatchesTheWireFixtureCases() throws {
        let fixtures: [(PurposeCondition, Bool)] = [
            (PurposeCondition(allowedPurposeRefs: [contact]), true),
            (PurposeCondition(allowedPurposeRefs: []), false),
            (PurposeCondition(allowedPurposeRefs: [contact, contact]), false),
            (PurposeCondition(allowedPurposeRefs: ["purpose://prompt.unknown"]), false),
            (PurposeCondition(allowedPurposeRefs: ["purpose://candidate.x"]), false),
            (PurposeCondition(allowedPurposeRefs: ["purpose://unknown"]), false),
            (PurposeCondition(allowedPurposeRefs: ["purpose://Contact.Communication"]), false),
            (PurposeCondition(allowedPurposeRefs: ["contact.communication"]), false),
            (PurposeCondition(allowedPurposeRefs: ["purpose://contact..communication"]), false),
            (PurposeCondition(allowedPurposeRefs: ["purpose://contact communication"]), false),
            (PurposeCondition(allowedPurposeRefs: [contact], appliesToKeypaths: []), false),
        ]
        for (condition, valid) in fixtures {
            XCTAssertEqual(condition.isValid, valid, condition.allowedPurposeRefs.description)
        }
    }

    // MARK: test.pc.notation

    func testAnInvalidConditionIsUnmetAtAdmissionAndRefusesEveryUse() async {
        let invalid = PurposeCondition(allowedPurposeRefs: ["purpose://candidate.x"])
        let state = await invalid.isMet(context: .init(source: nil, target: nil, identity: Identity()))
        XCTAssertEqual(state, .unmet)
        XCTAssertEqual(invalid.evaluate(declared: "purpose://candidate.x"), .invalidCondition)
    }

    // MARK: test.pc.missing / unknown / outside / parent-only / exact-allowed

    func testEveryUseMustDeclareAnExactAllowedPurpose() {
        let condition = PurposeCondition(allowedPurposeRefs: [contact])
        XCTAssertEqual(condition.evaluate(declared: nil), .missing)
        XCTAssertEqual(condition.evaluate(declared: ""), .missing)
        XCTAssertEqual(condition.evaluate(declared: "purpose://prompt.unknown"), .unknown)
        XCTAssertEqual(condition.evaluate(declared: "purpose://contact comm"), .invalidRef)
        XCTAssertEqual(condition.evaluate(declared: coordinate), .notAllowed)
        // Refs are names, not paths: neither a parent nor a child matches.
        XCTAssertEqual(condition.evaluate(declared: "purpose://contact"), .notAllowed)
        XCTAssertEqual(condition.evaluate(declared: "purpose://contact.communication.email"), .notAllowed)
        XCTAssertEqual(condition.evaluate(declared: contact), .allowed)
    }

    func testCoverageIsByKeypathAndAllCoveringConditionsMustAccept() {
        let send = PurposeCondition(allowedPurposeRefs: [contact, coordinate], appliesToKeypaths: ["sendMessage"])
        let narrower = PurposeCondition(allowedPurposeRefs: [contact], appliesToKeypaths: ["sendMessage"])
        XCTAssertEqual(PurposeCondition.evaluate(conditions: [send], keypath: "inbox", declared: nil), .notNarrowed)
        XCTAssertEqual(PurposeCondition.evaluate(conditions: [send], keypath: "sendMessage.x", declared: nil), .missing)
        XCTAssertEqual(PurposeCondition.evaluate(conditions: [send], keypath: "sendMessageX", declared: nil), .notNarrowed)
        XCTAssertEqual(PurposeCondition.evaluate(conditions: [send, narrower], keypath: "sendMessage", declared: coordinate), .notAllowed)
        XCTAssertEqual(PurposeCondition.evaluate(conditions: [send, narrower], keypath: "sendMessage", declared: contact), .allowed)
    }

    // MARK: test.pc.subset-property, test.pc.no-grant-no-access

    func testWithTheConditionAccessIsAlwaysASubsetOfAccessWithoutIt() {
        let requester = Identity()
        let grants: [[Grant]] = [
            [],
            [Grant(keypath: "sendMessage", permission: "-w--")],
            [Grant(keypath: "inbox", permission: "r---")],
            [Grant(keypath: "sendMessage", permission: "-w--"), Grant(keypath: "inbox", permission: "r---")],
        ]
        let uses = [("sendMessage", "-w--"), ("inbox", "r---"), ("sendMessage", "r---"), ("other", "-w--")]
        let purposes: [String?] = [nil, contact, coordinate, "purpose://prompt.unknown", "bad"]
        let conditionSets: [[PurposeCondition]] = [
            [PurposeCondition(allowedPurposeRefs: [contact])],
            [PurposeCondition(allowedPurposeRefs: [contact], appliesToKeypaths: ["sendMessage"])],
            [PurposeCondition(allowedPurposeRefs: [])],
        ]
        for grantSet in grants {
            for (keypath, access) in uses {
                for purpose in purposes {
                    let request = CellAuthorizationRequest(
                        cellUUID: "cell", identityDomain: "private", keypath: keypath,
                        requestedAccess: access, requester: requester, purposeRef: purpose)
                    let without = decide(request, grants: grantSet, contractConditions: [], template: [])
                    for conditions in conditionSets {
                        for placement in 0..<2 {
                            let with = placement == 0
                                ? decide(request, grants: grantSet, contractConditions: conditions, template: [])
                                : decide(request, grants: grantSet, contractConditions: [], template: conditions)
                            if with.allowed {
                                XCTAssertTrue(without.allowed, "\(keypath) \(access) \(String(describing: purpose)) widened access")
                            }
                            if grantSet.isEmpty {
                                XCTAssertFalse(with.allowed, "a purpose granted access without a grant")
                            }
                        }
                    }
                }
            }
        }
    }

    func testADeniedPurposeHasItsOwnPathAndReasonCode() {
        let request = CellAuthorizationRequest(
            cellUUID: "cell", identityDomain: "private", keypath: "sendMessage",
            requestedAccess: "-w--", requester: Identity(), purposeRef: coordinate)
        let decision = decide(
            request,
            grants: [Grant(keypath: "sendMessage", permission: "-w--")],
            contractConditions: [PurposeCondition(allowedPurposeRefs: [contact])],
            template: [])
        XCTAssertFalse(decision.allowed)
        XCTAssertEqual(decision.path, .deniedPurpose)
        XCTAssertEqual(decision.reasonCode, "purpose_not_allowed")
    }

    func testTheOwnerPathIsNotNarrowed() {
        let request = CellAuthorizationRequest(
            cellUUID: "cell", identityDomain: "private", keypath: "sendMessage",
            requestedAccess: "-w--", requester: Identity(), purposeRef: nil)
        let decision = CellAuthorizationPolicy.decide(
            request: request, ownerReferenceMatches: true, ownerUUIDMatches: true,
            ownerProofValid: true, contracts: [], cellSpecificAllowed: false,
            templatePurposeConditions: [PurposeCondition(allowedPurposeRefs: [contact])])
        XCTAssertTrue(decision.allowed)
    }

    // MARK: test.pc.admission-subset / widen / empty (through a real Contract)

    func testAdmissionAcceptsANarrowerListAndRejectsAWiderOrEmptyOne() async throws {
        let template = PurposeCondition(allowedPurposeRefs: [contact, coordinate], appliesToKeypaths: ["sendMessage"])
        let cases: [(PurposeCondition?, AgreementState)] = [
            (nil, .signed),
            (template, .signed),
            (PurposeCondition(allowedPurposeRefs: [contact], appliesToKeypaths: ["sendMessage"]), .signed),
            (PurposeCondition(allowedPurposeRefs: [contact, coordinate, "purpose://contact.followup"], appliesToKeypaths: ["sendMessage"]), .rejected),
            (PurposeCondition(allowedPurposeRefs: ["purpose://contact.followup"], appliesToKeypaths: ["sendMessage"]), .rejected),
            (PurposeCondition(allowedPurposeRefs: [contact]), .rejected),
            (PurposeCondition(allowedPurposeRefs: [], appliesToKeypaths: ["sendMessage"]), .rejected),
        ]
        for (requested, expected) in cases {
            let f = await admissionFixture(template: template)
            let agreement = f.cell.agreementTemplate.publicDescriptorSnapshotOrSelf()
            agreement.state = .signed
            agreement.duration = 3600
            agreement.signatories = [f.owner.publicIdentitySnapshot(), f.member.publicIdentitySnapshot()]
            agreement.conditions = f.cell.agreementTemplate.conditions + (requested.map { [$0 as any Condition] } ?? [])
            let contract = try await Contract.signed(agreement: agreement, issuer: f.owner,
                subject: f.member.publicIdentitySnapshot(), domain: f.cell.identityDomain, targetCellUUID: f.cell.uuid)
            let state = await f.cell.acceptExternallySignedAgreement(contract, for: f.member)
            XCTAssertEqual(state, expected, String(describing: requested?.allowedPurposeRefs))
        }
    }

    // MARK: test.pc.checked-on-every-use through a real Contract and set dispatch

    func testAnAdmittedMemberMustDeclareAnAllowedPurposeOnEveryUse() async throws {
        let template = PurposeCondition(allowedPurposeRefs: [contact], appliesToKeypaths: ["send"])
        let f = await admissionFixture(template: template)
        let agreement = f.cell.agreementTemplate.publicDescriptorSnapshotOrSelf()
        agreement.state = .signed
        agreement.duration = 3600
        agreement.signatories = [f.owner.publicIdentitySnapshot(), f.member.publicIdentitySnapshot()]
        let contract = try await Contract.signed(agreement: agreement, issuer: f.owner,
            subject: f.member.publicIdentitySnapshot(), domain: f.cell.identityDomain, targetCellUUID: f.cell.uuid)
        let admitted = await f.cell.acceptExternallySignedAgreement(contract, for: f.member)
        XCTAssertEqual(admitted, .signed)

        let allowed = await f.cell.authorizationDecision(requestedAccess: "-w--", at: "send", for: f.member, purposeRef: contact)
        XCTAssertTrue(allowed.allowed)
        XCTAssertNotNil(allowed.contractRef)
        for (purpose, code) in [(nil, "purpose_missing"), ("purpose://prompt.unknown", "purpose_unknown"), (coordinate, "purpose_not_allowed")] as [(String?, String)] {
            let denied = await f.cell.authorizationDecision(requestedAccess: "-w--", at: "send", for: f.member, purposeRef: purpose)
            XCTAssertFalse(denied.allowed, String(describing: purpose))
            XCTAssertEqual(denied.reasonCode, code)
        }
        // A keypath the condition does not cover is decided by its grant alone.
        let read = await f.cell.authorizationDecision(requestedAccess: "r---", at: "inbox", for: f.member)
        XCTAssertTrue(read.allowed)

        // Through set dispatch: the payload's purposeRef is the declared purpose.
        let received = ReceivedBox()
        await f.cell.addInterceptForSet(requester: f.owner, key: "send") { _, value, _ in
            await received.store(value)
            return .string("ok")
        }
        let ok = try await f.cell.set(keypath: "send", value: .object(["purposeRef": .string(contact)]), requester: f.member)
        XCTAssertEqual(ok, .string("ok"))
        do {
            _ = try await f.cell.set(keypath: "send", value: .object(["purposeRef": .string(coordinate)]), requester: f.member)
            XCTFail("a purpose outside the agreement was accepted")
        } catch CellAuthorizationError.denied(let decision) {
            XCTAssertEqual(decision.reasonCode, "purpose_not_allowed")
        }
        do {
            _ = try await f.cell.set(keypath: "send", value: .object(["text": .string("no purpose")]), requester: f.member)
            XCTFail("a use without a purpose was accepted")
        } catch CellAuthorizationError.denied(let decision) {
            XCTAssertEqual(decision.reasonCode, "purpose_missing")
        }
        let count = await received.count
        XCTAssertEqual(count, 1)
    }

    // MARK: Helpers

    private func decide(
        _ request: CellAuthorizationRequest,
        grants: [Grant],
        contractConditions: [PurposeCondition],
        template: [PurposeCondition]
    ) -> CellAuthorizationDecision {
        let agreement = Agreement(owner: Identity())
        agreement.grants = grants
        agreement.conditions = contractConditions
        return CellAuthorizationPolicy.decide(
            request: request, ownerReferenceMatches: false, ownerUUIDMatches: false,
            ownerProofValid: false, contracts: grants.isEmpty ? [] : [agreement],
            cellSpecificAllowed: false, templatePurposeConditions: template)
    }

    private struct AdmissionFixture {
        let owner: Identity
        let member: Identity
        let cell: GeneralCell
    }

    private func identity(_ vault: EphemeralIdentityVault) async -> Identity {
        let uuid = UUID().uuidString
        var identity = Identity(uuid, displayName: uuid, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: UUID().uuidString)
        return identity
    }

    private func admissionFixture(template: PurposeCondition) async -> AdmissionFixture {
        let ownerVault = EphemeralIdentityVault(), hostVault = EphemeralIdentityVault(), memberVault = EphemeralIdentityVault()
        let owner = await identity(ownerVault), member = await identity(memberVault)
        CellBase.defaultIdentityVault = hostVault
        let cell = await GeneralCell(owner: owner.publicIdentitySnapshot())
        let agreement = Agreement(owner: owner.publicIdentitySnapshot())
        agreement.name = "Purpose test"
        agreement.grants = [Grant(keypath: "send", permission: "-w--"),
                            Grant(keypath: "sendMessage", permission: "-w--"),
                            Grant(keypath: "inbox", permission: "r---")]
        agreement.conditions = [template]
        agreement.signatories = [owner.publicIdentitySnapshot()]
        agreement.duration = 60 * 60 * 24
        cell.agreementTemplate = agreement
        return AdmissionFixture(owner: owner, member: member, cell: cell)
    }
}

private actor ReceivedBox {
    private var values = [ValueType]()
    func store(_ value: ValueType) { values.append(value) }
    var count: Int { values.count }
}

private extension Agreement {
    func publicDescriptorSnapshotOrSelf() -> Agreement {
        (try? publicDescriptorSnapshot()) ?? self
    }
}
