// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@_spi(HAVENRuntime) @testable import CellBase

/// purpose://candidate.signert-opprinnelse
final class CellOriginProofTests: XCTestCase {
    private var savedVault: IdentityVaultProtocol?
    private var savedMasterKey: Data?

    override func setUp() {
        savedVault = CellBase.defaultIdentityVault
        savedMasterKey = CellBase.persistedCellMasterKey
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = savedVault
        CellBase.persistedCellMasterKey = savedMasterKey
    }

    // MARK: Helpers

    private let cellUUID = "3F2504E0-4F89-41D3-9A0C-0305E82C3301"
    private let otherCellUUID = "9B2504E0-4F89-41D3-9A0C-0305E82C3302"

    private func element(_ content: FlowElementValueType = .object(["name": .string("Kari")]),
                         _ type: FlowElementContentType? = .object) -> FlowElement {
        var element = FlowElement(id: "e1", title: "t", content: content,
                                  properties: type.map { .init(type: .event, contentType: $0) })
        element.topic = "connections"
        return element
    }

    private struct Setup {
        let owner: Identity
        let key: CellSigningKey
        let statement: CellOwnershipStatement
        let signer: CellOriginSigner
    }

    private func makeSetup(issuedAt: Date = Date(), validity: TimeInterval = 3600) async throws -> Setup {
        let vault = MockIdentityVault()
        let identity = await vault.identity(for: "owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(identity)
        let key = CellSigningKey(cellUUID: cellUUID)
        let statement = try await CellOwnershipStatement(
            cellUUID: cellUUID, cellPublicKey: key.publicKey, owner: owner, issuedAt: issuedAt, validity: validity
        ).signed(by: owner)
        return Setup(owner: owner, key: key, statement: statement, signer: try CellOriginSigner(key: key, ownership: statement))
    }

    /// Through the same coding the bridge uses.
    private func overBridge(_ element: FlowElement) throws -> FlowElement {
        let data = try JSONEncoder().encode(BridgeCommand(cmd: "response", payload: .flowElement(element), cid: 1))
        let command = try JSONDecoder().decode(BridgeCommand.self, from: data)
        guard case let .flowElement(received)? = command.payload else { throw CellOriginError.contentDoesNotSurviveWire }
        return received
    }

    private func verify(_ element: FlowElement, knowing owner: Identity?) -> CellOriginVerdict {
        let known = owner?.signingPublicKeyFingerprint
        return CellOriginVerifier.verify(element) { $0 == known ? "relations.entities.club" : nil }
    }

    // MARK: test.opprinnelse.bro

    func testEveryShapeThatSurvivesTheBridgeVerifiesAndTheRestIsNotSigned() async throws {
        let setup = try await makeSetup()
        let wrap: (ValueType) -> FlowElementValueType = { .object(["k": $0]) }
        let survives: [(String, FlowElementValueType, FlowElementContentType?)] = [
            ("string", .string("hei"), .string), ("data", .data(Data([1, 2, 3])), .base64),
            ("o.string", wrap(.string("a")), .object), ("o.uuid", wrap(.string(cellUUID)), .object),
            ("o.base64like", wrap(.string("aGVp")), .object), ("o.date", wrap(.string("2027-01-02T11:00:00Z")), .object),
            ("o.bool", wrap(.bool(true)), .object), ("o.integer", wrap(.integer(5)), .object),
            ("o.number", wrap(.number(5)), .object), ("o.float", wrap(.float(1.5)), .object),
            ("o.float2", wrap(.float(2.0)), .object), ("o.data", wrap(.data(Data([1, 2, 3]))), .object),
            ("o.null", wrap(.null), .object), ("o.list", wrap(.list([.string("a"), .string("b")])), .object),
            ("o.emptylist", wrap(.list([])), .object),
            ("o.nested", wrap(.object(["a": .string("b"), "n": .integer(1)])), .object),
            ("o.empty", .object([:]), .object), ("o.identity", wrap(.identity(setup.owner)), .object),
            ("o.text", wrap(.string("æøå / \" \\ 😀 \u{2028}\n")), .object)
        ]
        for (name, content, type) in survives {
            let signed = try setup.signer.sign(element(content, type))
            let verdict = verify(try overBridge(overBridge(signed)), knowing: setup.owner)
            XCTAssertTrue(verdict.isConfirmed, "\(name): \(verdict)")
        }
        let lost: [(String, FlowElementValueType)] = [
            ("number", .number(3)), ("list", .list([.string("a")])), ("string", .string("a"))
        ]
        for (name, content) in lost {
            XCTAssertThrowsError(try setup.signer.sign(element(content, nil)), name)
        }
        XCTAssertThrowsError(try setup.signer.sign(element(wrap(.integer(Int.max)), .object)), "above 2^53")
    }

    // MARK: test.opprinnelse.signering

    func testACellCannotSignForAnotherCell() async throws {
        let setup = try await makeSetup()
        var lying = element()
        lying.origin = otherCellUUID
        let signed = try setup.signer.sign(lying)
        XCTAssertEqual(signed.origin, cellUUID, "the signer states its own cell, whatever it was given")

        var renamed = signed
        renamed.origin = otherCellUUID
        XCTAssertEqual(verify(renamed, knowing: setup.owner), .mismatch(.originIsAnotherCell))
        renamed.originProof?.cellUUID = otherCellUUID
        XCTAssertFalse(verify(renamed, knowing: setup.owner).isConfirmed)
        XCTAssertThrowsError(try CellOriginSigner(key: CellSigningKey(cellUUID: otherCellUUID), ownership: setup.statement))
    }

    func testEveryChangeAfterSigningIsAMismatch() async throws {
        let setup = try await makeSetup()
        let signed = try setup.signer.sign(element())
        XCTAssertTrue(verify(signed, knowing: setup.owner).isConfirmed)
        let changes: [(String, (inout FlowElement) -> Void)] = [
            ("content", { $0.content = .object(["name": .string("Per")]) }), ("topic", { $0.topic = "other" }),
            ("id", { $0.id = "e2" }), ("title", { $0.title = "u" }),
            ("type", { $0.properties = .init(type: .alert, contentType: .object) }),
            ("signedAt", { $0.originProof?.signedAt -= 1 }), ("reference", { $0.originProof?.ownershipRef = "00" }),
            ("signature", { $0.originProof?.cellSignature = Data(repeating: 1, count: 64) }),
            ("no signature", { $0.originProof?.cellSignature = nil })
        ]
        for (name, change) in changes {
            var changed = signed
            change(&changed)
            guard case .mismatch = verify(changed, knowing: setup.owner) else { XCTFail(name); continue }
        }
        var hops = signed
        hops.hops = 3
        XCTAssertTrue(verify(hops, knowing: setup.owner).isConfirmed, "transport state is not content")
    }

    // MARK: test.opprinnelse.erklaering

    func testForgedOwnershipIsRefused() async throws {
        let setup = try await makeSetup()
        let attackerVault = MockIdentityVault()
        // Same uuid as the owner, another key.
        var forged = Identity(setup.owner.uuid, displayName: "forged", identityVault: attackerVault)
        await attackerVault.addIdentity(identity: &forged, for: "forged")
        let attackerKey = CellSigningKey(cellUUID: cellUUID)
        let vouched = try await CellOwnershipStatement(cellUUID: cellUUID, cellPublicKey: attackerKey.publicKey, owner: forged)
            .signed(by: forged)
        let fake = try CellOriginSigner(key: attackerKey, ownership: vouched).sign(element())
        guard case .unknownOwner = verify(fake, knowing: setup.owner) else { return XCTFail("same uuid must not be enough") }
        let pinned = CellOriginVerifier.verify(fake, expectedOwnerKeyFingerprint: setup.owner.signingPublicKeyFingerprint) { _ in "x" }
        XCTAssertEqual(pinned, .mismatch(.ownerChanged))

        // Claims the real owner's key but cannot sign with it.
        var claimed = try CellOwnershipStatement(cellUUID: cellUUID, cellPublicKey: attackerKey.publicKey, owner: setup.owner)
        claimed.ownerSignature = vouched.ownerSignature
        XCTAssertFalse(claimed.hasValidSignature)
        XCTAssertThrowsError(try CellOriginSigner(key: attackerKey, ownership: claimed))

        // Another key put into the real statement.
        var swapped = setup.statement
        swapped.cellPublicKey = attackerKey.publicKey
        XCTAssertFalse(swapped.hasValidSignature)
    }

    func testExpiredFutureAndRevokedAreNotConfirmed() async throws {
        let setup = try await makeSetup(issuedAt: Date(timeIntervalSinceNow: -7200), validity: 3600)
        let late = try setup.signer.sign(element())
        XCTAssertEqual(verify(late, knowing: setup.owner), .unconfirmed(.ownershipExpired))
        let inTime = try setup.signer.sign(element(), at: Date(timeIntervalSinceNow: -5400))
        XCTAssertTrue(verify(inTime, knowing: setup.owner).isConfirmed, "signed while the vouching was valid")

        let fresh = try await makeSetup()
        let future = try fresh.signer.sign(element(), at: Date(timeIntervalSinceNow: 1800))
        XCTAssertEqual(verify(future, knowing: fresh.owner), .unconfirmed(.ownershipExpired))

        let signed = try fresh.signer.sign(element())
        let revocation = try await CellOwnershipRevocation(of: fresh.statement, by: fresh.owner)
        let known = { (_: String) -> String? in "x" }
        XCTAssertEqual(CellOriginVerifier.verify(signed, revocations: [revocation], entityForOwnerKey: known),
                       .unconfirmed(.ownershipRevoked))
        var forged = revocation
        forged.ownerSignature = Data(repeating: 1, count: 64)
        XCTAssertTrue(CellOriginVerifier.verify(signed, revocations: [forged], entityForOwnerKey: known).isConfirmed,
                      "only the owner can revoke")
    }

    // MARK: test.opprinnelse.eier

    func testConfirmedNeedsTheOwnerAmongMyOwnEntities() async throws {
        let setup = try await makeSetup()
        let signed = try overBridge(setup.signer.sign(element()))
        let owner = try XCTUnwrap(setup.owner.signingPublicKeyFingerprint)
        XCTAssertEqual(verify(signed, knowing: nil), .unknownOwner(cellUUID: cellUUID, ownerKeyFingerprint: owner))
        XCTAssertEqual(verify(signed, knowing: setup.owner),
                       .confirmed(cellUUID: cellUUID, ownerKeyFingerprint: owner, entityReference: "relations.entities.club"))
        let unvouched = try CellOriginSigner(key: setup.key, ownership: nil).sign(element())
        XCTAssertEqual(verify(unvouched, knowing: setup.owner), .unconfirmed(.ownerHasNotVouched))
    }

    // MARK: test.opprinnelse.usignert

    func testUnsignedAndOldPeersWorkAsBefore() async throws {
        let setup = try await makeSetup()
        XCTAssertEqual(verify(element(), knowing: setup.owner), .unconfirmed(.unsigned))
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(element())) as? [String: Any]
        XCTAssertNil(plain?["originProof"], "an unsigned element has the same wire form as before")

        var wire = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(setup.signer.sign(element()))) as? [String: Any])
        wire["originProof"] = "garbage"
        let read = try JSONDecoder().decode(FlowElement.self, from: JSONSerialization.data(withJSONObject: wire))
        XCTAssertEqual(verify(read, knowing: setup.owner), .unconfirmed(.unsigned))
    }

    // MARK: Running cells

    private func firstElement(from cell: GeneralCell, requester: Identity, emit: @escaping () -> Void) async throws -> FlowElement {
        let received = expectation(description: "flow")
        received.assertForOverFulfill = false
        let box = Box()
        let flow = try await cell.flow(requester: requester)
        let cancellable = flow.sink(receiveCompletion: { _ in }, receiveValue: { box.value = $0; received.fulfill() })
        emit()
        await fulfillment(of: [received], timeout: 5)
        cancellable.cancel()
        return try XCTUnwrap(box.value)
    }

    private final class Box: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: FlowElement?
        var value: FlowElement? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    func testARunningCellSignsOnlyItsOwnFlowAndOnlyItsOwnerCanVouch() async throws {
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        let found = await vault.identity(for: "owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(found)
        let foundStranger = await vault.identity(for: "stranger", makeNewIfNotFound: true)
        let stranger = try XCTUnwrap(foundStranger)
        let cell = await GeneralCell(owner: owner)
        let made = await cell.makeCellOwnedFlowEmitterForRuntimeBinding(requester: owner)
        let emit = try XCTUnwrap(made)

        let before = try await firstElement(from: cell, requester: owner) { emit(self.element()) }
        XCTAssertNil(before.originProof, "off until someone turns it on")

        let store = EphemeralCellKeyStore()
        do {
            try await cell.enableOriginSigning(keyStore: store, requester: stranger)
            XCTFail("a stranger turned signing on")
        } catch { XCTAssertEqual(error as? CellOriginError, .notOwner) }

        let vouched = try await cell.enableOriginSigning(keyStore: store, requester: owner)
        XCTAssertFalse(vouched)
        let unvouched = try await firstElement(from: cell, requester: owner) { emit(self.element()) }
        XCTAssertEqual(verify(unvouched, knowing: owner), .unconfirmed(.ownerHasNotVouched))

        let draft = try await cell.ownershipStatementDraft()
        let wrong = try await CellOwnershipStatement(cellUUID: cell.uuid, cellPublicKey: draft.cellPublicKey, owner: stranger)
            .signed(by: stranger)
        do {
            try await cell.acceptOwnershipStatement(wrong)
            XCTFail("a stranger vouched as owner")
        } catch { XCTAssertEqual(error as? CellOriginError, .ownerMismatch) }

        let statement = try await draft.signed(by: owner)
        try await cell.acceptOwnershipStatement(statement)
        let signed = try await firstElement(from: cell, requester: owner) { emit(self.element()) }
        XCTAssertTrue(verify(signed, knowing: owner).isConfirmed)

        var injected = element()
        injected.origin = cell.uuid
        let pushed = try await firstElement(from: cell, requester: owner) { cell.pushFlowElement(injected, requester: owner) }
        XCTAssertEqual(verify(pushed, knowing: owner), .unconfirmed(.unsigned), "what others push is never signed")

        let revocation = try await CellOwnershipRevocation(of: statement, by: owner)
        try await cell.acceptOwnershipRevocation(revocation)
        let after = try await firstElement(from: cell, requester: owner) { emit(self.element()) }
        XCTAssertEqual(verify(after, knowing: owner), .unconfirmed(.ownerHasNotVouched))
        do {
            try await cell.acceptOwnershipStatement(statement)
            XCTFail("a revoked statement came back")
        } catch { XCTAssertEqual(error as? CellOriginError, .revoked) }
    }

    /// An owner on their own device cannot be made to vouch through the login bridge.
    func testTheBridgeDoesNotSignAnOwnershipStatement() async throws {
        let setup = try await makeSetup()
        let remote = setup.owner.publicIdentitySnapshot()
        remote.identityVault = BridgeIdentityVault()
        let draft = try CellOwnershipStatement(cellUUID: cellUUID, cellPublicKey: setup.key.publicKey, owner: remote)
        do {
            _ = try await draft.signed(by: remote)
            XCTFail("the bridge signed")
        } catch { XCTAssertTrue(error is IdentitySigningChallengeError, "\(error)") }
    }

    // MARK: test.opprinnelse.videre

    func testForwardingKeepsTheProofAndChangingTakesOver() async throws {
        let setup = try await makeSetup()
        let signed = try setup.signer.sign(element())
        let relay = CellOriginSigningState()

        var unchanged = signed
        unchanged.hops += 1
        relay.takeOverIfChanged(&unchanged, from: signed, cellUUID: otherCellUUID)
        XCTAssertTrue(verify(unchanged, knowing: setup.owner).isConfirmed)

        var changed = signed
        changed.content = .object(["name": .string("Per")])
        relay.takeOverIfChanged(&changed, from: signed, cellUUID: otherCellUUID)
        XCTAssertEqual(changed.origin, otherCellUUID)
        XCTAssertEqual(verify(changed, knowing: setup.owner), .unconfirmed(.unsigned))

        relay.install(try CellOriginSigner(key: CellSigningKey(cellUUID: otherCellUUID), ownership: nil), store: EphemeralCellKeyStore())
        var resigned = signed
        resigned.title = "changed"
        relay.takeOverIfChanged(&resigned, from: signed, cellUUID: otherCellUUID)
        XCTAssertEqual(resigned.originProof?.cellUUID, otherCellUUID)

        var tampered = signed
        tampered.title = "changed on the way"
        var relayed = tampered
        relay.takeOverIfChanged(&relayed, from: tampered, cellUUID: otherCellUUID)
        XCTAssertEqual(verify(relayed, knowing: setup.owner), .mismatch(.contentChanged), "a relay must not hide tampering")
    }

    func testProofSurvivesARealForwardingCellAndAnInterceptThatChangesContentTakesOver() async throws {
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        let found = await vault.identity(for: "owner", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(found)
        let source = await GeneralCell(owner: owner)
        let relay = await GeneralCell(owner: owner)
        try await source.enableOriginSigning(keyStore: EphemeralCellKeyStore(), requester: owner)
        let statement = try await source.ownershipStatementDraft().signed(by: owner)
        try await source.acceptOwnershipStatement(statement)
        let made = await source.makeCellOwnedFlowEmitterForRuntimeBinding(requester: owner)
        let emit = try XCTUnwrap(made)
        _ = try await relay.attach(emitter: source, label: "source", requester: owner)
        try await relay.absorbFlow(label: "source", requester: owner)

        let forwarded = try await firstElement(from: relay, requester: owner) { emit(self.element()) }
        XCTAssertEqual(forwarded.origin, source.uuid)
        XCTAssertTrue(verify(forwarded, knowing: owner).isConfirmed)

        await relay.addIntercept(requester: owner) { element, _ in
            var changed = element
            changed.title = "changed by relay"
            return changed
        }
        let changed = try await firstElement(from: relay, requester: owner) { emit(self.element()) }
        XCTAssertEqual(changed.title, "changed by relay")
        XCTAssertEqual(changed.origin, relay.uuid)
        XCTAssertNil(changed.originProof)
    }

    // MARK: Key store

    func testKeyFileIsEncryptedBoundToItsCellAndStable() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        CellBase.persistedCellMasterKey = Data(repeating: 7, count: 32)
        let first = try await FileCellKeyStore(directory: directory).signingKey(forCell: cellUUID)
        let reopened = FileCellKeyStore(directory: directory)
        let second = try await reopened.signingKey(forCell: cellUUID)
        XCTAssertEqual(first.publicKey, second.publicKey, "same key after a restart")

        let file = directory.appendingPathComponent("\(cellUUID).cellkey")
        let stored = try Data(contentsOf: file)
        XCTAssertNil(stored.range(of: first.rawRepresentation))
        XCTAssertFalse(String(decoding: stored, as: UTF8.self).contains(first.rawRepresentation.base64EncodedString()))
        try FileManager.default.copyItem(at: file, to: directory.appendingPathComponent("\(otherCellUUID).cellkey"))
        do {
            _ = try await reopened.signingKey(forCell: otherCellUUID)
            XCTFail("another cell opened the key")
        } catch {}
        do {
            _ = try await reopened.signingKey(forCell: "../escape")
            XCTFail("path escape")
        } catch { XCTAssertEqual(error as? CellOriginError, .invalidCellUUID) }

        let setup = try await makeSetup()
        try await reopened.setOwnershipStatement(setup.statement, forCell: cellUUID)
        try await reopened.recordRevoked("ref", forCell: cellUUID)
        let later = FileCellKeyStore(directory: directory)
        let statement = try await later.ownershipStatement(forCell: cellUUID)
        XCTAssertEqual(statement, setup.statement)
        let revoked = try await later.isRevoked("ref", forCell: cellUUID)
        XCTAssertTrue(revoked)
    }

    func testWithoutAMasterKeyNothingIsWritten() async throws {
        guard ProcessInfo.processInfo.environment["CELL_PERSISTENCE_MASTER_KEY_B64"] == nil else { throw XCTSkip("master key in environment") }
        CellBase.persistedCellMasterKey = nil
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            _ = try await FileCellKeyStore(directory: directory).signingKey(forCell: cellUUID)
            XCTFail("wrote a key without encryption")
        } catch {}
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
    }
}
