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

final class ChatContentTests: XCTestCase {
    private final class Room: GeneralCell {
        private let chat: ChatContent
        private enum Storage: String, CodingKey { case chat }

        required init(owner: Identity) async {
            chat = ChatContent(topic: "discussion", messagesLimit: 2)
            await super.init(owner: owner)
            agreementTemplate.conditions = [GeneralCell.groupInvitationCondition]
            agreementAdmissionPolicy = .automaticWhenConditionsMet
            agreementTemplate.grants = [
                Grant(keypath: "chat.messages", permission: "r---"),
                Grant(keypath: "chat.state", permission: "r---"),
                Grant(keypath: "chat.sendMessage", permission: "-w--"),
                Grant(keypath: "chat.send", permission: "-w--"),
                Grant(keypath: "feed", permission: "r---")
            ]
        }

        required init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: Storage.self)
            chat = try fields.decode(ChatContent.self, forKey: .chat)
            try super.init(from: decoder)
        }

        override func encode(to encoder: Encoder) throws {
            try super.encode(to: encoder)
            var fields = encoder.container(keyedBy: Storage.self)
            try fields.encode(chat, forKey: .chat)
        }

        override func installCellRuntimeBindingsForAccess() async throws {
            try await enableGroupInvitations()
            let host = storedOwnerIdentity
            guard let emit = await makeCellOwnedFlowEmitterForRuntimeBinding(requester: host) else {
                throw FlowError.denied
            }
            let origin = uuid
            let content = chat
            let object = ExploreContract.schema(type: "object")
            await registerGet(key: "chat.messages", owner: host, returns: ExploreContract.listSchema(item: object)) { _ in
                content.messages(scopeID: origin)
            }
            await registerGet(key: "chat.state", owner: host, returns: object) { _ in
                content.state(scopeID: origin)
            }
            for key in ["chat.send", "chat.sendMessage"] {
                await registerSet(key: key, owner: host,
                    input: ExploreContract.oneOfSchema(options: [ExploreContract.schema(type: "string"), object]),
                    returns: object, flowEffects: [ExploreContract.flowEffect(trigger: .set, topic: "chat.message",
                                                                           contentType: "object")]) { requester, payload in
                    content.send(payload, requester: requester, origin: origin, emit: emit)
                }
            }
        }
    }

    private func person(_ label: String, uuid: String = UUID().uuidString) async -> Identity {
        let vault = EphemeralIdentityVault()
        var identity = Identity(uuid, displayName: label, identityVault: vault)
        await vault.addIdentity(identity: &identity, for: "private")
        return identity
    }

    private func denied(_ room: Room, _ requester: Identity) async throws {
        for path in ["chat.messages", "chat.state"] {
            do {
                _ = try await room.get(keypath: path, requester: requester)
                XCTFail(path)
            } catch CellAuthorizationError.denied { }
        }
        for path in ["chat.sendMessage", "chat.send"] {
            do {
                _ = try await room.set(keypath: path, value: .string("blocked"), requester: requester)
                XCTFail(path)
            } catch CellAuthorizationError.denied { }
        }
    }

    func testRoomOwnsOneContractAndPublishesOnlyTheProvenSender() async throws {
        let owner = await person("host")
        let member = await person("guest")
        let wrong = await person("wrong", uuid: member.uuid)
        let room = await Room(owner: owner)
        try await room.invite(member, expiresAt: nil, requester: owner)
        try await denied(room, member)
        let client = await GeneralCell(owner: member)
        let attached = try await client.attach(emitter: room, label: "room", requester: member)
        XCTAssertEqual(attached, .connected)
        try await denied(room, wrong)
        let flow = try await room.flow(requester: member)
        let received = expectation(description: "message on the room feed")
        let ended = expectation(description: "room authorization withdrawn")
        let subscription = flow.sink(receiveCompletion: { completion in
            guard case let .failure(error) = completion else { return XCTFail("Missing denial") }
            XCTAssertEqual(error as? StreamState, .denied)
            ended.fulfill()
        }, receiveValue: { event in
            guard event.topic == "chat.message", case let .object(fields) = event.content else { return }
            XCTAssertEqual(event.origin, room.uuid)
            XCTAssertEqual(ExploreContract.string(from: fields["ownerUUID"]), member.uuid)
            XCTAssertEqual(ExploreContract.string(from: fields["content"]), "hello")
            received.fulfill()
        })
        defer { subscription.cancel() }
        let result = try await room.set(keypath: "chat.sendMessage", value: .object([
            "content": .string("hello"), "owner": .identity(owner.publicIdentitySnapshot()),
            "ownerUUID": .string(owner.uuid), "sender": .string(owner.uuid)
        ]), requester: member)
        XCTAssertEqual(ExploreContract.string(from: ExploreContract.object(from: result)?["status"]), "sent")
        await fulfillment(of: [received], timeout: 3)
        let history = try await room.get(keypath: "chat.messages", requester: member)
        let row = try XCTUnwrap(ExploreContract.object(from: ExploreContract.list(from: history)?.first))
        XCTAssertEqual(ExploreContract.string(from: row["ownerUUID"]), member.uuid)
        let installed = await room.currentAuthorizationSnapshot()
        XCTAssertEqual(installed.contracts.count, 1)
        XCTAssertEqual(installed.contracts.first?.targetCellUUID, room.uuid)
        try await room.removeMember(uuid: member.uuid, signingKeyFingerprint: nil, requester: owner)
        await fulfillment(of: [ended], timeout: 3)
        try await denied(room, member)
        _ = try await room.set(keypath: "chat.send", value: .string("host"), requester: owner)
    }

    func testRoomRestoresBoundedChatWithoutInnerAuthorizationState() async throws {
        let owner = await person("host")
        let room = await Room(owner: owner)
        for body in ["first", "second", "third"] {
            _ = try await room.set(keypath: "chat.send", value: .string(body), requester: owner)
        }
        let data = try JSONEncoder().encode(room)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let part = try XCTUnwrap(saved["chat"] as? [String: Any])
        XCTAssertEqual(part.keys.sorted(), ["chatMessageHistory", "messagesLimit", "topic"])
        let restored = try JSONDecoder().decode(Room.self, from: data)
        let state = try await restored.get(keypath: "chat.state", requester: owner)
        let fields = try XCTUnwrap(ExploreContract.object(from: state))
        XCTAssertEqual(ExploreContract.string(from: fields["topic"]), "discussion")
        let history = try XCTUnwrap(ExploreContract.list(from: fields["messages"]))
        XCTAssertEqual(history.compactMap { ExploreContract.string(from: ExploreContract.object(from: $0)?["content"]) },
                       ["second", "third"])
    }
}
