// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@testable import CellBase

final class FeedbackInboxCellTests: XCTestCase {
    private final class Storage: CellStorage {
        enum Failure: Error { case unavailable }
        private var snapshots: [String: Data] = [:]
        var rejectWrites = false

        func storeCell(cellName: String, cell: Codable, uuid: String) throws {
            guard !rejectWrites else { throw Failure.unavailable }
            snapshots[uuid] = try CellJSONCoder.encodeCell(cellClassName: cellName, cell: cell)
        }

        func loadEmitCell(with uuid: String, decoder: CellJSONCoder) throws -> Emit {
            guard let data = snapshots[uuid], let cell = try decoder.decodeEmitCell(from: data) else {
                throw Failure.unavailable
            }
            return cell
        }

        func loadEmitCell(at path: String, decoder: CellJSONCoder) throws -> Emit {
            throw Failure.unavailable
        }
    }

    private let storage = Storage()
    private var oldResolver: CellResolverProtocol?
    private var oldUtility: TypedCellUtility?

    override func setUpWithError() throws {
        try super.setUpWithError()
        XCTAssertFalse(CellBase.debugValidateAccessForEverything)
        let resolver = CellResolver.sharedInstance
        oldResolver = CellBase.defaultCellResolver
        oldUtility = resolver.tcUtility
        let utility = TypedCellUtility(storage: storage)
        try utility.register(name: "FeedbackInboxCell", type: FeedbackInboxCell.self)
        resolver.tcUtility = utility
        CellBase.defaultCellResolver = resolver
    }

    override func tearDownWithError() throws {
        CellBase.defaultCellResolver = oldResolver
        CellResolver.sharedInstance.tcUtility = oldUtility
        try super.tearDownWithError()
    }

    private func identity(_ name: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var result = Identity(uuid, displayName: name, identityVault: vault)
        await vault.addIdentity(identity: &result, for: "private")
        return result
    }

    private func admit(_ identity: Identity, to cell: FeedbackInboxCell) async throws {
        let request = try cell.agreementTemplate.publicDescriptorSnapshot()
        let state = await cell.addAgreement(request, for: identity)
        XCTAssertEqual(state, .signed)
    }

    private func submission(_ text: String = "Cannot open", kind: String = "bug") -> Object {
        ["clientId": .string("local-1"), "kind": .string(kind), "text": .string(text),
         "context": .list([.object(["key": .string("page"), "label": .string("Page"), "value": .string("A")])]),
         "purposeTree": .object(["nodes": .list([
             .object(["id": .string("a"), "name": .string("Open")]),
             .object(["id": .string("b"), "name": .string("Read"), "parentId": .string("a"), "ref": .string("r")])
         ])]), "attachments": .list([.string("ref-1")])]
    }

    private func set(_ cell: FeedbackInboxCell, _ key: String, _ fields: Object,
                     as requester: Identity, expecting status: String = "ok") async throws -> Object {
        let result = try await cell.set(keypath: key, value: .object(fields), requester: requester)
        let object = try XCTUnwrap(ExploreContract.object(from: result))
        XCTAssertEqual(object["status"], .string(status), key)
        return object
    }

    private func rows(_ cell: FeedbackInboxCell, _ key: String, as requester: Identity) async throws -> [Object] {
        let value = try await cell.get(keypath: key, requester: requester)
        return try XCTUnwrap(ExploreContract.list(from: value)).map { try XCTUnwrap(ExploreContract.object(from: $0)) }
    }

    private func denied(_ action: () async throws -> Void, needsAgreement: Bool = false,
                        file: StaticString = #filePath, line: UInt = #line) async throws {
        do {
            try await action()
            XCTFail("Expected authorization failure", file: file, line: line)
        } catch CellAuthorizationError.denied(let decision) {
            XCTAssertFalse(decision.allowed, file: file, line: line)
            if needsAgreement {
                XCTAssertTrue(decision.userMessage?.contains("avtale") == true, file: file, line: line)
            }
        }
    }

    func testTE1SignedSubmissionReachesOwnerOnce() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let cell = await FeedbackInboxCell(owner: owner)
        XCTAssertTrue(cell.agreementTemplate.conditions.first is LoginCondition)
        let grants = cell.agreementTemplate.grants
        XCTAssertEqual(grants.count, 2)
        XCTAssertEqual(grants.first { $0.keypath == "feedback.mine" }?.permission.fullPermissionString, "r-------")
        XCTAssertEqual(grants.first { $0.keypath == "feedback.submit" }?.permission.fullPermissionString, "-w------")
        try await admit(a, to: cell)
        let receipt = try await set(cell, "feedback.submit", submission(), as: a)
        XCTAssertEqual(receipt["number"], .integer(1))
        XCTAssertNotNil(ExploreContract.string(from: receipt["id"]))
        XCTAssertNotNil(receipt["receivedAt"])
        let messages = try await rows(cell, "feedback.pending", as: owner)
        XCTAssertEqual(messages.count, 1)
        let first = try XCTUnwrap(messages.first)
        XCTAssertEqual(first["id"], receipt["id"])
        XCTAssertEqual(first["status"], .string("received"))
        XCTAssertEqual(ExploreContract.object(from: first["sender"])?["uuid"], .string(a.uuid))
        let context = try XCTUnwrap(ExploreContract.list(from: first["context"])?.first)
        XCTAssertEqual(ExploreContract.object(from: context)?["value"], .string("A"))
        let tree = try XCTUnwrap(ExploreContract.object(from: first["purposeTree"]))
        let node = try XCTUnwrap(ExploreContract.list(from: tree["nodes"])?.last)
        XCTAssertEqual(ExploreContract.object(from: node)?["parentId"], .string("a"))
        XCTAssertEqual(ExploreContract.list(from: first["attachments"])?.first, .string("ref-1"))
    }

    func testTE2MissingLoginAgreementAndRevocationDenyAccess() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let cell = await FeedbackInboxCell(owner: owner)
        let descriptor = a.publicIdentitySnapshot()
        let condition = try XCTUnwrap(cell.agreementTemplate.conditions.first as? LoginCondition)
        let signedIn = await condition.isMet(context: .init(source: nil, target: cell, identity: a))
        XCTAssertEqual(signedIn, .met)
        let login = await condition.isMet(context: .init(source: nil, target: cell, identity: descriptor))
        XCTAssertEqual(login, .unmet)
        let refused = await cell.addAgreement(try cell.agreementTemplate.publicDescriptorSnapshot(), for: descriptor)
        XCTAssertEqual(refused, .rejected)
        for requester in [descriptor, a] {
            try await denied({
                _ = try await cell.set(keypath: "feedback.submit", value: .object(submission()), requester: requester)
            }, needsAgreement: true)
        }
        try await admit(a, to: cell)
        _ = try await set(cell, "feedback.submit", submission(), as: a)
        try await denied({
            _ = try await cell.get(keypath: "feedback.mine", requester: descriptor)
        }, needsAgreement: true)
        await cell.removeMember(uuid: a.uuid, requester: owner)
        try await denied { _ = try await cell.get(keypath: "feedback.mine", requester: a) }
        try await denied { _ = try await cell.set(keypath: "feedback.submit", value: .object(submission()), requester: a) }
        let pending = try await rows(cell, "feedback.pending", as: owner)
        XCTAssertEqual(pending.count, 1)
    }

    func testTE3OwnerOperationsAndOtherSendersArePrivate() async throws {
        let owner = await identity("Owner"), a = await identity("A"), b = await identity("B")
        let cell = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: cell)
        try await admit(b, to: cell)
        let receipt = try await set(cell, "feedback.submit", submission(), as: a)
        let id = try XCTUnwrap(receipt["id"])
        let canReadFeed = await cell.validateAccess("r---", at: "feed", for: a)
        XCTAssertFalse(canReadFeed)
        try await denied { _ = try await cell.get(keypath: "feedback.pending", requester: a) }
        try await denied { _ = try await cell.get(keypath: "feedback.pending", requester: owner.publicIdentitySnapshot()) }
        for (key, field, text) in [("feedback.take", "externalRef", "link"),
                                   ("feedback.setStatus", "status", "resolved"), ("feedback.reply", "text", "OK")] {
            try await denied {
                _ = try await cell.set(keypath: key, value: .object(["id": id, field: .string(text)]), requester: a)
            }
        }
        let other = try await rows(cell, "feedback.mine", as: b)
        XCTAssertTrue(other.isEmpty)
        let pending = try await rows(cell, "feedback.pending", as: owner)
        XCTAssertEqual(pending.first?["status"], .string("received"))
        XCTAssertEqual(pending.first?["reply"], .null)
    }

    func testTE4ConcurrentRetryReturnsOriginalReceipt() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let cell = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: cell)
        async let first = set(cell, "feedback.submit", submission(), as: a)
        async let second = set(cell, "feedback.submit", submission(), as: a)
        let (one, two) = try await (first, second)
        for field in ["id", "number", "receivedAt"] {
            XCTAssertNotNil(one[field])
            XCTAssertEqual(one[field], two[field])
        }
        let pending = try await rows(cell, "feedback.pending", as: owner)
        XCTAssertEqual(pending.count, 1)
    }

    func testTF1OwnerStatusAndReplyReachSenderAndFlow() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let cell = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: cell)
        let flow = try await cell.flow(requester: owner)
        let events = ["feedback.submit", "feedback.setStatus", "feedback.reply"]
        let expected = events.map { expectation(description: $0) }
        let subscription = flow.sink(receiveCompletion: { _ in }, receiveValue: { event in
            guard event.topic == "feedback", event.origin == cell.uuid,
                  let index = events.firstIndex(of: event.title) else { return }
            expected[index].fulfill()
        })
        defer { subscription.cancel() }
        let receipt = try await set(cell, "feedback.submit", submission(), as: a)
        let id = try XCTUnwrap(receipt["id"])
        _ = try await set(cell, "feedback.take", ["id": id, "externalRef": .string("issue-1")], as: owner)
        _ = try await set(cell, "feedback.setStatus", ["id": id, "status": .string("inProgress")], as: owner)
        _ = try await set(cell, "feedback.reply", ["id": id, "text": .string("Investigating")], as: owner)
        let mine = try await rows(cell, "feedback.mine", as: a)
        XCTAssertEqual(mine.first?["status"], .string("inProgress"))
        XCTAssertEqual(mine.first?["reply"], .string("Investigating"))
        XCTAssertNil(mine.first?["externalRef"])
        await fulfillment(of: expected, timeout: 3)
    }

    func testTF2SameClientIdIsPrivateToEachSender() async throws {
        let owner = await identity("Owner"), a = await identity("A"), b = await identity("B")
        let cell = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: cell)
        try await admit(b, to: cell)
        let first = try await set(cell, "feedback.submit", submission("First"), as: a)
        let second = try await set(cell, "feedback.submit", submission("Second", kind: "wish"), as: b)
        XCTAssertNotEqual(first["id"], second["id"])
        XCTAssertEqual(second["number"], .integer(2))
        for (sender, text) in [(a, "First"), (b, "Second")] {
            let mine = try await rows(cell, "feedback.mine", as: sender)
            XCTAssertEqual(mine.count, 1)
            XCTAssertEqual(mine.first?["text"], .string(text))
        }
        let differentKey = await identity("Other key", uuid: a.uuid)
        try await denied { _ = try await cell.get(keypath: "feedback.mine", requester: differentKey) }
    }

    func testRoundTripPreservesTakenMessageStatusReplyAndReceipt() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let cell = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: cell)
        let receipt = try await set(cell, "feedback.submit", submission(), as: a)
        let id = try XCTUnwrap(receipt["id"])
        _ = try await set(cell, "feedback.take", ["id": id, "externalRef": .string("ref")], as: owner)
        _ = try await set(cell, "feedback.setStatus", ["id": id, "status": .string("resolved")], as: owner)
        _ = try await set(cell, "feedback.reply", ["id": id, "text": .string("Done")], as: owner)
        let restored = try JSONDecoder().decode(FeedbackInboxCell.self, from: JSONEncoder().encode(cell))
        XCTAssertEqual(restored.uuid, cell.uuid)
        XCTAssertTrue(restored.agreementTemplate.conditions.first is LoginCondition)
        let pending = try await rows(restored, "feedback.pending", as: owner)
        XCTAssertTrue(pending.isEmpty)
        let mine = try await rows(restored, "feedback.mine", as: a)
        XCTAssertEqual(mine.count, 1)
        XCTAssertEqual(mine.first?["id"], id)
        XCTAssertEqual(mine.first?["text"], .string("Cannot open"))
        XCTAssertEqual(mine.first?["status"], .string("resolved"))
        XCTAssertEqual(mine.first?["reply"], .string("Done"))
        let again = try await set(restored, "feedback.submit", submission(), as: a)
        XCTAssertEqual(again["id"], id)
        XCTAssertEqual(again["receivedAt"], receipt["receivedAt"])
    }

    func testInvalidSubmissionsAndFailedStorageLeaveInboxEmpty() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let cell = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: cell)
        var malformed = submission()
        malformed["purposeTree"] = .object(["nodes": .list([.object(["id": .string("missing name")])])])
        for (fields, code) in [(submission(kind: "unknown"), "invalid_kind"), (submission("  "), "empty_text"),
                               (malformed, "invalid_input")] {
            let error = try await set(cell, "feedback.submit", fields, as: a, expecting: "error")
            XCTAssertEqual(error["code"], .string(code))
        }
        storage.rejectWrites = true
        let error = try await set(cell, "feedback.submit", submission(), as: a, expecting: "error")
        XCTAssertEqual(error["code"], .string("storage_unverified"))
        let pending = try await rows(cell, "feedback.pending", as: owner)
        XCTAssertTrue(pending.isEmpty)
        storage.rejectWrites = false
        let retry = try await set(cell, "feedback.submit", submission(), as: a)
        XCTAssertEqual(retry["number"], .integer(1))
    }

    func testIndependentInboxesAndReplacementConditionSurviveDecode() async throws {
        let owner = await identity("Owner"), a = await identity("A")
        let first = await FeedbackInboxCell(owner: owner), other = await FeedbackInboxCell(owner: owner)
        try await admit(a, to: first)
        _ = try await set(first, "feedback.submit", submission(), as: a)
        try await denied { _ = try await other.get(keypath: "feedback.mine", requester: a) }
        let empty = try await rows(other, "feedback.pending", as: owner)
        XCTAssertTrue(empty.isEmpty)
        first.agreementTemplate.conditions = [LookupCondition(keypath: "target.membership")]
        let restored = try JSONDecoder().decode(FeedbackInboxCell.self, from: JSONEncoder().encode(first))
        try await denied { _ = try await restored.get(keypath: "feedback.mine", requester: a) }
        XCTAssertTrue(restored.agreementTemplate.conditions.first is LookupCondition)
        let request = try restored.agreementTemplate.publicDescriptorSnapshot()
        let rejected = await restored.addAgreement(request, for: a, authorizedBy: owner)
        XCTAssertEqual(rejected, .rejected)
    }
}
