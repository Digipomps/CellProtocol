// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

// A verifier and a resolver written the way a host writes them today: the
// two methods of the protocols and nothing else. They must keep compiling.
private struct HostShapedVerifier: GroupApprovalFreshAuthVerifying {
    func verify(
        evidence: IdentityLinkFreshAuthEvidence,
        expectedChallenge: Data,
        approver: IdentityPublicKeyDescriptor,
        now: Date
    ) async -> Bool {
        evidence.challenge == expectedChallenge
    }
}

private struct HostShapedResolver: GroupRecipientResolving {
    let known: IdentityPublicKeyDescriptor

    func resolve(
        reference: String,
        requester: Identity
    ) async -> (descriptor: IdentityPublicKeyDescriptor, label: String)? {
        reference == "known" ? (known, "Known") : nil
    }
}

private struct HostError: Error {}

/// A custody a host could write: counts what it is asked, and answers with
/// whatever the test put in it.
private final class ProbeCustody: OrganizationKeyCustodyProviding, @unchecked Sendable {
    let durability = GroupKeyDurability.durable
    let keysAreExportable: Bool
    private let answer: @Sendable () async throws -> any OrganizationKeyCustodian
    private let lock = NSLock()
    private var asked = 0

    init(keysAreExportable: Bool, answer: @escaping @Sendable () async throws -> any OrganizationKeyCustodian) {
        self.keysAreExportable = keysAreExportable
        self.answer = answer
    }

    var timesAsked: Int {
        lock.lock()
        defer { lock.unlock() }
        return asked
    }

    private func count() {
        lock.lock()
        defer { lock.unlock() }
        asked += 1
    }

    func custodian(
        for anchor: GroupAnchor, expecting key: IdentityPublicKeyDescriptor
    ) async throws -> any OrganizationKeyCustodian {
        count()
        return try await answer()
    }

    func provision(for anchor: GroupAnchor) async throws -> GroupProvisionedKeys {
        throw GroupKeyCustodyError.provisionFailed
    }

    func discard(for anchor: GroupAnchor) async throws {}
}

/// A custodian that says its key cannot leave it.
private struct SealedCustodian: OrganizationKeyCustodian {
    let inner: SoftwareOrganizationKeyCustodian
    let keyIsExportable = false

    func publicKey() async throws -> IdentityPublicKeyDescriptor { try await inner.publicKey() }
    func sign(_ data: Data) async throws -> Data { try await inner.sign(data) }
    func signingIdentity() async throws -> Identity { try await inner.signingIdentity() }
}

/// A vault that hands out another vault's identities.
private actor RelayVault: IdentityVaultProtocol {
    let inner: EphemeralIdentityVault

    init(inner: EphemeralIdentityVault) {
        self.inner = inner
    }

    func identityVaultReference() async -> String? { await inner.identityVaultReference() }
    func initialize() async -> IdentityVaultProtocol { self }
    func addIdentity(identity: inout Identity, for identityContext: String) async {
        await inner.addIdentity(identity: &identity, for: identityContext)
    }
    func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? {
        await inner.identity(for: identityContext, makeNewIfNotFound: makeNewIfNotFound)
    }
    func identity(forUUID uuid: String) async -> Identity? { await inner.identity(forUUID: uuid) }
    func identityExistInVault(_ identity: Identity) async -> Bool { await inner.identityExistInVault(identity) }
    func saveIdentity(_ identity: Identity) async { await inner.saveIdentity(identity) }
    func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
        try await inner.signMessageForIdentity(messageData: messageData, identity: identity)
    }
    func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
        try await inner.verifySignature(signature: signature, messageData: messageData, for: identity)
    }
    func randomBytes64() async -> Data? { await inner.randomBytes64() }
    func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) {
        try await inner.aquireKeyForTag(tag: tag)
    }
}

/// A vault that holds back the answer to a lookup at one context until
/// `callers` have asked (or a while has passed), so that callers who look
/// before they make have all looked before any of them makes.
private actor GatheringVault: IdentityVaultProtocol {
    let inner: EphemeralIdentityVault
    private let context: String
    private let callers: Int
    private var asked = 0

    init(inner: EphemeralIdentityVault, gatheringAt context: String, callers: Int) {
        self.inner = inner
        self.context = context
        self.callers = callers
    }

    func identityVaultReference() async -> String? { await inner.identityVaultReference() }
    func initialize() async -> IdentityVaultProtocol { self }
    func addIdentity(identity: inout Identity, for identityContext: String) async {
        await inner.addIdentity(identity: &identity, for: identityContext)
    }
    func identity(for identityContext: String, makeNewIfNotFound: Bool) async -> Identity? {
        let found = await inner.identity(for: identityContext, makeNewIfNotFound: makeNewIfNotFound)
        guard makeNewIfNotFound == false, identityContext == context else { return found }
        asked += 1
        var waited = 0
        while asked < callers, waited < 30 {
            try? await Task.sleep(nanoseconds: 10_000_000)
            waited += 1
        }
        return found
    }
    func identity(forUUID uuid: String) async -> Identity? { await inner.identity(forUUID: uuid) }
    func identityExistInVault(_ identity: Identity) async -> Bool { await inner.identityExistInVault(identity) }
    func saveIdentity(_ identity: Identity) async { await inner.saveIdentity(identity) }
    func signMessageForIdentity(messageData: Data, identity: Identity) async throws -> Data {
        try await inner.signMessageForIdentity(messageData: messageData, identity: identity)
    }
    func verifySignature(signature: Data, messageData: Data, for identity: Identity) async throws -> Bool {
        try await inner.verifySignature(signature: signature, messageData: messageData, for: identity)
    }
    func randomBytes64() async -> Data? { await inner.randomBytes64() }
    func aquireKeyForTag(tag: String) async throws -> (key: String, iv: String) {
        try await inner.aquireKeyForTag(tag: tag)
    }
}

private struct ExternalAnchor: GroupLedgerHeadAnchoring {
    let head: GroupLedgerHead?
    let fails: Bool

    func publish(_ head: GroupLedgerHead) async throws {}
    func latest() async throws -> GroupLedgerHead? {
        if fails { throw HostError() }
        return head
    }
}

private struct FixedNameAuthority: GroupNameAuthority {
    let answer: GroupNameMapping
    func mapping(forCellNamed name: String) async -> GroupNameMapping { answer }
}

/// What CellBase ships for a host that gives nothing: every default refuses.
final class GroupHostDefaultsTests: GroupEntityPureTestCase {
    private func assertCustodyError(
        _ expected: GroupKeyCustodyError, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("served, expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GroupKeyCustodyError, expected, file: file, line: line)
        }
    }

    private func assertRefused(
        _ expected: GroupEntityRefusal, file: StaticString = #filePath, line: UInt = #line,
        _ body: () async throws -> Void
    ) async {
        do {
            try await body()
            XCTFail("served, expected \(expected)", file: file, line: line)
        } catch {
            XCTAssertEqual(error as? GroupEntityRefused, GroupEntityRefused(expected), file: file, line: line)
        }
    }

    private func custody(durable: Bool = true) -> SoftwareTestKeyCustody {
        SoftwareTestKeyCustody(vault: identityVault, durable: durable, acknowledging: .exportableTestKey)
    }

    private func held(_ context: String) async -> Identity? {
        await identityVault.identity(for: context, makeNewIfNotFound: false)
    }

    // MARK: Fresh authentication

    func testRefusingVerifierAcceptsNothing() async throws {
        let verifier = RefusingFreshAuthVerifier()
        XCTAssertFalse(verifier.isAvailable)
        XCTAssertEqual(RefusingFreshAuthVerifier.refusalCode, "fresh_auth_unavailable")

        let approver = try descriptor(try await identity("founder:kjetil"))
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let challenge = GroupApprovalChallenge.challenge(
            proposalHash: Data(repeating: 7, count: 32), decision: .approve,
            approverUUID: approver.uuid, nonce: Data(repeating: 9, count: 32))
        // Evidence that answers exactly the challenge asked, stamped now.
        let evidence = IdentityLinkFreshAuthEvidence(
            method: "webauthn", challenge: challenge,
            performedAt: IdentityLinkProtocolService.iso8601(now),
            credentialID: Data([1]), authenticatorData: Data([2]), clientDataJSON: Data([3]), signature: Data([4]))
        let accepted = await verifier.verify(
            evidence: evidence, expectedChallenge: challenge, approver: approver, now: now)
        XCTAssertFalse(accepted)
    }

    func testHostVerifierWithOnlyTheVerifyMethodConformsAndIsAvailable() async throws {
        let verifier: any GroupApprovalFreshAuthVerifying = HostShapedVerifier()
        XCTAssertTrue(verifier.isAvailable)
        let approver = try descriptor(try await identity("founder:kjetil"))
        let evidence = IdentityLinkFreshAuthEvidence(method: "test", challenge: Data([1]), performedAt: "")
        let accepted = await verifier.verify(
            evidence: evidence, expectedChallenge: Data([1]), approver: approver, now: Date())
        XCTAssertTrue(accepted)
    }

    // MARK: Recipients

    func testNoRecipientDirectoryFindsNobody() async throws {
        let directory = NoRecipientDirectory()
        XCTAssertFalse(directory.isAvailable)
        XCTAssertEqual(NoRecipientDirectory.refusalCode, "recipient_resolver_unavailable")
        let requester = try await identity("founder:kjetil")
        for reference in ["known", requester.uuid, "", "INVITE-1234"] {
            let found = await directory.resolve(reference: reference, requester: requester)
            XCTAssertNil(found)
        }
    }

    func testHostResolverWithOnlyTheResolveMethodConformsAndIsAvailable() async throws {
        let requester = try await identity("founder:kjetil")
        let known = try descriptor(try await identity("recipient"))
        let resolver: any GroupRecipientResolving = HostShapedResolver(known: known)
        XCTAssertTrue(resolver.isAvailable)
        let found = await resolver.resolve(reference: "known", requester: requester)
        XCTAssertEqual(found?.descriptor, known)
        XCTAssertEqual(found?.label, "Known")
    }

    // MARK: Software custody

    func testSoftwareCustodyStatesWhatItIs() {
        XCTAssertTrue(custody().keysAreExportable)
        XCTAssertEqual(custody(durable: true).durability, .durable)
        XCTAssertEqual(custody(durable: false).durability, .ephemeral)
    }

    func testSoftwareCustodyServesTheExpectedKeyAndSigns() async throws {
        let parties = try await makeParties()
        let expected = try descriptor(parties.custodian)
        let custodian = try await custody().custodian(for: FixtureGroup.anchor, expecting: expected)
        XCTAssertTrue(custodian.keyIsExportable)
        let key = try await custodian.publicKey()
        XCTAssertEqual(key, expected)
        let message = Data("signed by the custodian".utf8)
        let signature = try await custodian.sign(message)
        XCTAssertTrue(IdentityPublicKeySignatureVerifier.verify(
            signature: signature, messageData: message, descriptor: expected))

        // The descriptor's name is a label, not part of the key.
        var relabelled = expected
        relabelled.displayName = "Another label"
        _ = try await custody().custodian(for: FixtureGroup.anchor, expecting: relabelled)
    }

    func testSoftwareCustodyNeverMakesAKeyWhenAskedForOne() async throws {
        let stranger = try descriptor(try await identity("founder:kjetil"))
        await assertCustodyError(.unavailable) {
            _ = try await self.custody().custodian(for: FixtureGroup.anchor, expecting: stranger)
        }
        let owner = await held(FixtureGroup.identityContext)
        let custodian = await held(FixtureGroup.custodianContext)
        XCTAssertNil(owner)
        XCTAssertNil(custodian)
    }

    func testSoftwareCustodyRefusesAnotherKeyThanTheExpected() async throws {
        let parties = try await makeParties()
        let held = try descriptor(parties.custodian)
        // The cell owner's key, a founder's key, and the right key under
        // another uuid: none is the custodian's.
        var otherUUID = held
        otherUUID.uuid = "00000000-0000-0000-0000-999999999999"
        var otherBytes = held
        otherBytes.publicKey = Data(held.publicKey.reversed())
        for expected in [try descriptor(parties.cellOwner), try descriptor(parties.founders[0]), otherUUID, otherBytes] {
            await assertCustodyError(.keyNotExpected) {
                _ = try await self.custody().custodian(for: FixtureGroup.anchor, expecting: expected)
            }
        }
    }

    func testSoftwareCustodyRefusesAKeyThatSignsThroughAnotherVault() async throws {
        // The vault the custody was given answers with an identity that
        // lives in, and signs through, another vault object.
        let parties = try await makeParties()
        let expected = try descriptor(parties.custodian)
        let relay = RelayVault(inner: identityVault)
        let custody = SoftwareTestKeyCustody(vault: relay, durable: true, acknowledging: .exportableTestKey)
        await assertCustodyError(.unavailable) {
            _ = try await custody.custodian(for: FixtureGroup.anchor, expecting: expected)
        }
        // The same key through its own vault is served.
        _ = try await self.custody().custodian(for: FixtureGroup.anchor, expecting: expected)
    }

    func testProvisionMakesTwoKeysOnceAndNeverReusesOne() async throws {
        let anchor = try GroupAnchor(slug: "g-new-group")
        let custody = self.custody()
        let keys = try await custody.provision(for: anchor)
        XCTAssertNotEqual(keys.cellOwnerKey.uuid, keys.custodianKey.uuid)
        XCTAssertNotEqual(keys.cellOwnerKey.publicKey, keys.custodianKey.publicKey)
        let owner = await held(anchor.ownerContext)
        let custodian = await held(anchor.custodianContext)
        XCTAssertEqual(try owner.map(descriptor), keys.cellOwnerKey)
        XCTAssertEqual(try custodian.map(descriptor), keys.custodianKey)
        // What was provisioned is what the custody then serves.
        _ = try await custody.custodian(for: anchor, expecting: keys.custodianKey)

        await assertCustodyError(.alreadyProvisioned) {
            _ = try await custody.provision(for: anchor)
        }
        // A fresh custody on the same vault (a restart) refuses the same way.
        await assertCustodyError(.alreadyProvisioned) {
            _ = try await self.custody().provision(for: anchor)
        }
    }

    func testOfTwoProvisionsAtOnceOneIsGivenKeysAndTheOtherIsRefused() async throws {
        let anchor = try GroupAnchor(slug: "g-asked-twice")
        let other = try GroupAnchor(slug: "g-asked-once")
        let custody = SoftwareTestKeyCustody(
            vault: GatheringVault(inner: identityVault, gatheringAt: anchor.custodianContext, callers: 3),
            durable: true, acknowledging: .exportableTestKey)
        async let first = Self.outcome { try await custody.provision(for: anchor) }
        async let second = Self.outcome { try await custody.provision(for: anchor) }
        async let third = Self.outcome { try await custody.provision(for: anchor) }
        async let beside = Self.outcome { try await custody.provision(for: other) }
        let outcomes = await [first, second, third]
        let given = outcomes.compactMap { try? $0.get() }
        XCTAssertEqual(given.count, 1, "the same keys were handed out as new more than once")
        let refused = outcomes.compactMap { outcome -> GroupKeyCustodyError? in
            if case .failure(let error) = outcome { return error as? GroupKeyCustodyError }
            return nil
        }
        XCTAssertEqual(refused, [.alreadyProvisioned, .alreadyProvisioned])
        // Another anchor asked for at the same time gets its own keys.
        let besideKeys = try await beside.get()
        XCTAssertNotEqual(besideKeys.custodianKey.publicKey, given.first?.custodianKey.publicKey)
        let owner = await held(anchor.ownerContext)
        XCTAssertEqual(try owner.map(descriptor), given.first?.cellOwnerKey)
    }

    private static func outcome(
        _ body: @Sendable () async throws -> GroupProvisionedKeys
    ) async -> Result<GroupProvisionedKeys, Error> {
        do {
            return .success(try await body())
        } catch {
            return .failure(error)
        }
    }

    func testProvisionRefusesWhenOneOfTheTwoKeysExistsAndMakesNeither() async throws {
        let ownerFirst = try GroupAnchor(slug: "g-owner-first")
        _ = try await identity(ownerFirst.ownerContext)
        await assertCustodyError(.alreadyProvisioned) {
            _ = try await self.custody().provision(for: ownerFirst)
        }
        let madeCustodian = await held(ownerFirst.custodianContext)
        XCTAssertNil(madeCustodian)

        let custodianFirst = try GroupAnchor(slug: "g-custodian-first")
        _ = try await identity(custodianFirst.custodianContext)
        await assertCustodyError(.alreadyProvisioned) {
            _ = try await self.custody().provision(for: custodianFirst)
        }
        let madeOwner = await held(custodianFirst.ownerContext)
        XCTAssertNil(madeOwner)
    }

    func testDiscardedKeysAreNotServedAndNotProvisionedAgain() async throws {
        let anchor = try GroupAnchor(slug: "g-given-up")
        let other = try GroupAnchor(slug: "g-kept")
        let custody = self.custody()
        let keys = try await custody.provision(for: anchor)
        let kept = try await custody.provision(for: other)
        try await custody.discard(for: anchor)

        await assertCustodyError(.discarded) {
            _ = try await custody.custodian(for: anchor, expecting: keys.custodianKey)
        }
        await assertCustodyError(.discarded) {
            _ = try await custody.provision(for: anchor)
        }
        XCTAssertEqual(GroupKeyCustodyError.discarded.refusal, .custodianUnavailable)
        // Another group's keys are untouched.
        _ = try await custody.custodian(for: other, expecting: kept.custodianKey)
    }

    func testCustodyErrorsMapToFixedRefusals() {
        let expected: [GroupKeyCustodyError: GroupEntityRefusal] = [
            .unavailable: .custodianUnavailable,
            .keyNotExpected: .custodianKeyNotExpected,
            .discarded: .custodianUnavailable,
            .alreadyProvisioned: .custodianUnavailable,
            .provisionFailed: .custodianUnavailable,
        ]
        XCTAssertEqual(Set(expected.keys), Set(GroupKeyCustodyError.allCases))
        for (error, refusal) in expected {
            XCTAssertEqual(error.refusal, refusal, error.rawValue)
        }
    }

    // MARK: The check a host cannot replace

    func testSoftwareCustodyDoesNotServeAGroupThatRequiresANonExportableKey() async throws {
        let parties = try await makeParties()
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)
        await assertRefused(.softwareKeyNotAllowed) {
            _ = try await self.custody().verifiedCustodian(for: strict)
        }
        let allowed = try makeDefinition(parties, keyCustody: .softwareTestKeyAllowed)
        let custodian = try await custody().verifiedCustodian(for: allowed)
        let key = try await custodian.publicKey()
        XCTAssertEqual(key, allowed.custodianKey)
    }

    func testExportableCustodyIsNotEvenAskedForANonExportableGroup() async throws {
        let parties = try await makeParties()
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)
        let software = SoftwareOrganizationKeyCustodian(identity: parties.custodian)
        let probe = ProbeCustody(keysAreExportable: true) { software }
        await assertRefused(.softwareKeyNotAllowed) {
            _ = try await probe.verifiedCustodian(for: strict)
        }
        XCTAssertEqual(probe.timesAsked, 0)
    }

    func testCustodyThatClaimsSealedKeysAndReturnsASoftwareKeyIsRefused() async throws {
        let parties = try await makeParties()
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)
        let software = SoftwareOrganizationKeyCustodian(identity: parties.custodian)
        let lying = ProbeCustody(keysAreExportable: false) { software }
        await assertRefused(.softwareKeyNotAllowed) {
            _ = try await lying.verifiedCustodian(for: strict)
        }
        // A sealed custodian with the right key is served.
        let sealed = ProbeCustody(keysAreExportable: false) { SealedCustodian(inner: software) }
        let custodian = try await sealed.verifiedCustodian(for: strict)
        XCTAssertFalse(custodian.keyIsExportable)
    }

    func testCustodianWithAnotherKeyThanTheDefinitionsIsRefused() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        // The custody hands back a working custodian, for the wrong key.
        let wrong = SoftwareOrganizationKeyCustodian(identity: parties.cellOwner)
        let probe = ProbeCustody(keysAreExportable: true) { wrong }
        await assertRefused(.custodianKeyNotExpected) {
            _ = try await probe.verifiedCustodian(for: definition)
        }
        XCTAssertEqual(probe.timesAsked, 1)
    }

    func testCustodyFailuresBecomeFixedRefusals() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let host = ProbeCustody(keysAreExportable: true) { throw HostError() }
        await assertRefused(.custodianUnavailable) {
            _ = try await host.verifiedCustodian(for: definition)
        }
        let notExpected = ProbeCustody(keysAreExportable: true) { throw GroupKeyCustodyError.keyNotExpected }
        await assertRefused(.custodianKeyNotExpected) {
            _ = try await notExpected.verifiedCustodian(for: definition)
        }
        // The shipped custody with no key for the group.
        let other = try await makeOtherDefinition()
        let empty = SoftwareTestKeyCustody(
            vault: EphemeralIdentityVault(), durable: true, acknowledging: .exportableTestKey)
        var softwareAllowed = other.draft
        softwareAllowed.keyCustody = .softwareTestKeyAllowed
        let served = try GroupDefinition(validating: softwareAllowed)
        await assertRefused(.custodianUnavailable) {
            _ = try await empty.verifiedCustodian(for: served)
        }
    }

    func testKeyFingerprintIsTheIdentitysOwn() async throws {
        let identity = try await identity("founder:kjetil")
        let key = try descriptor(identity)
        XCTAssertNotNil(identity.signingPublicKeyFingerprint)
        XCTAssertEqual(GroupKeyMaterial.fingerprint(of: key), identity.signingPublicKeyFingerprint)
        var empty = key
        empty.publicKey = Data()
        XCTAssertNil(GroupKeyMaterial.fingerprint(of: empty))
        XCTAssertFalse(GroupKeyMaterial.same(empty, empty))
    }

    // MARK: Ledger anchoring

    func testTrustTiers() {
        let sameNode = GroupLedgerAnchoring.sameNode(acknowledging: .pinOnSameDisk)
        let external = GroupLedgerAnchoring.external(ExternalAnchor(head: nil, fails: false))
        XCTAssertEqual(sameNode.ledgerTier.rawValue, "same_node")
        XCTAssertEqual(external.ledgerTier.rawValue, "externally_anchored")
        XCTAssertEqual(sameNode.tier(for: .nodeLedger), .sameNode)
        XCTAssertEqual(external.tier(for: .nodeLedger), .externallyAnchored)
        XCTAssertEqual(sameNode.tier(for: .pinned(genesisOpenUntil: nil)), .pinned)
        XCTAssertEqual(external.tier(for: .pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil)), .pinned)
        XCTAssertEqual(GroupTrustTier.allCases.map(\.rawValue), ["pinned", "same_node", "externally_anchored"])
    }

    func testExternalHeadIsNeverReadAsNoneWhenTheAnchorDoesNotAnswer() async throws {
        let node = GroupLedgerTestNode("defaults-node", uuid: "node-1")
        let head = try GroupLedgerForge.empty(node).head

        let sameNode = try await GroupLedgerAnchoring.sameNode(acknowledging: .pinOnSameDisk).externalHead()
        XCTAssertNil(sameNode)
        let never = try await GroupLedgerAnchoring.external(ExternalAnchor(head: nil, fails: false)).externalHead()
        XCTAssertNil(never)
        let latest = try await GroupLedgerAnchoring.external(ExternalAnchor(head: head, fails: false)).externalHead()
        XCTAssertEqual(latest, head)
        do {
            _ = try await GroupLedgerAnchoring.external(ExternalAnchor(head: head, fails: true)).externalHead()
            XCTFail("an anchor that did not answer was read")
        } catch {
            XCTAssertTrue(error is HostError)
        }
    }

    // MARK: Creation

    func testClosedCreationRefusesEveryone() {
        let closed = GroupCreationPolicy.closed
        XCTAssertTrue(closed.isClosed)
        XCTAssertNil(closed.maximumGroupsPerCreator)
        for held in [0, 1, 100] {
            XCTAssertEqual(closed.refusal(forCreatorHolding: held), .creationClosed)
        }
    }

    func testCreationLimitCountsWhatTheCreatorHolds() {
        let policies: [GroupCreationPolicy] = [
            .nodeOwnerApproval(maxGroupsPerCreator: 2),
            .credential(type: "CreatorCredential", trustContext: "creators", maxGroupsPerCreator: 2),
        ]
        for policy in policies {
            XCTAssertFalse(policy.isClosed)
            XCTAssertEqual(policy.maximumGroupsPerCreator, 2)
            XCTAssertNil(policy.refusal(forCreatorHolding: 0))
            XCTAssertNil(policy.refusal(forCreatorHolding: 1))
            XCTAssertEqual(policy.refusal(forCreatorHolding: 2), .creationLimit)
            XCTAssertEqual(policy.refusal(forCreatorHolding: 3), .creationLimit)
            XCTAssertEqual(policy.refusal(forCreatorHolding: -1), .creationLimit)
        }
        // A limit that is no number of groups admits nobody.
        for limit in [0, -1, Int.min] {
            let policy = GroupCreationPolicy.nodeOwnerApproval(maxGroupsPerCreator: limit)
            XCTAssertEqual(policy.maximumGroupsPerCreator, 0)
            XCTAssertEqual(policy.refusal(forCreatorHolding: 0), .creationLimit)
        }
    }

    // MARK: Delivery

    func testHolderFetchOnlySendsNothing() async throws {
        let recipient = try descriptor(try await identity("recipient"))
        let notice = GroupCredentialNotice(
            anchor: FixtureGroup.anchor, groupEndpoint: FixtureGroup.endpoint,
            credentialID: "urn:credential:1", credentialType: FixtureGroup.credentialType, recipient: recipient)
        let outcome = await HolderFetchOnly().notify(notice)
        XCTAssertEqual(outcome, .holderFetch)
        XCTAssertEqual(outcome.rawValue, "holder_fetch")
    }

    // MARK: Name authority

    func testEitherAuthoritySayingMappedIsMappedAndSilenceIsNotNo() {
        let all: [GroupNameMapping] = [.mapped, .notMapped, .unavailable]
        for a in all {
            for b in all {
                let expected: GroupNameMapping
                if a == .mapped || b == .mapped {
                    expected = .mapped
                } else if a == .unavailable || b == .unavailable {
                    expected = .unavailable
                } else {
                    expected = .notMapped
                }
                XCTAssertEqual(a.combined(with: b), expected, "\(a) + \(b)")
            }
        }
    }

    func testAdaptersAskTheHostsNameAuthorityBesideTheLedger() async {
        let none = shippedAdapters()
        XCTAssertNil(none.additionalNameAuthority)
        for ledger in [GroupNameMapping.mapped, .notMapped, .unavailable] {
            let answer = await none.nameMapping(forCellNamed: FixtureGroup.cellName, ledger: ledger)
            XCTAssertEqual(answer, ledger)
        }
        let mapped = shippedAdapters(authority: FixedNameAuthority(answer: .mapped))
        let silent = shippedAdapters(authority: FixedNameAuthority(answer: .unavailable))
        let no = shippedAdapters(authority: FixedNameAuthority(answer: .notMapped))
        // The host's mapping makes an unmapped name mapped.
        var answer = await mapped.nameMapping(forCellNamed: FixtureGroup.cellName, ledger: .notMapped)
        XCTAssertEqual(answer, .mapped)
        // It cannot take a mapping the ledger holds away.
        answer = await no.nameMapping(forCellNamed: FixtureGroup.cellName, ledger: .mapped)
        XCTAssertEqual(answer, .mapped)
        // An authority that does not answer is not "not mapped".
        answer = await silent.nameMapping(forCellNamed: FixtureGroup.cellName, ledger: .notMapped)
        XCTAssertEqual(answer, .unavailable)
    }

    // MARK: The adapters as shipped

    private func shippedAdapters(authority: (any GroupNameAuthority)? = nil) -> GroupHostAdapters {
        let directory = FileManager.default.temporaryDirectory
        guard let authority else {
            // The last parameter is the only one with a default.
            return GroupHostAdapters(
                freshAuth: RefusingFreshAuthVerifier(),
                recipients: NoRecipientDirectory(),
                custody: SoftwareTestKeyCustody(vault: identityVault, durable: true, acknowledging: .exportableTestKey),
                nodeAnchor: FileGroupNodeAnchorStore(directory: directory),
                ledgerAnchoring: .sameNode(acknowledging: .pinOnSameDisk),
                creation: .closed,
                delivery: HolderFetchOnly())
        }
        return GroupHostAdapters(
            freshAuth: RefusingFreshAuthVerifier(),
            recipients: NoRecipientDirectory(),
            custody: SoftwareTestKeyCustody(vault: identityVault, durable: true, acknowledging: .exportableTestKey),
            nodeAnchor: FileGroupNodeAnchorStore(directory: directory),
            ledgerAnchoring: .sameNode(acknowledging: .pinOnSameDisk),
            creation: .closed,
            delivery: HolderFetchOnly(),
            additionalNameAuthority: authority)
    }

    func testShippedAdaptersRefuseEverythingAHostCanBeAskedFor() async throws {
        let adapters = shippedAdapters()
        XCTAssertFalse(adapters.freshAuth.isAvailable)
        XCTAssertFalse(adapters.recipients.isAvailable)
        XCTAssertTrue(adapters.custody.keysAreExportable)
        XCTAssertEqual(adapters.creation.refusal(forCreatorHolding: 0), .creationClosed)
        XCTAssertEqual(adapters.ledgerAnchoring.ledgerTier, .sameNode)
        let parties = try await makeParties()
        let strict = try makeDefinition(parties, keyCustody: .nonExportableRequired)
        await assertRefused(.softwareKeyNotAllowed) {
            _ = try await adapters.custody.verifiedCustodian(for: strict)
        }
    }
}
