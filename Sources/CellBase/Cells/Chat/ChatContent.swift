// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Own this as a private part of the host cell. Call only inside the host's
/// authorized handlers. Feed events must go through the host's emitter.
/// The coding keys also allow decoding a legacy embedded ChatCell as content.
public final class ChatContent: Codable {
    private let lock = NSLock()
    private var history: [ChatMessage]
    public let messagesLimit: Int
    public let topic: String

    public init(topic: String = "chat", messagesLimit: Int = 200) {
        self.topic = topic
        self.messagesLimit = max(1, messagesLimit)
        history = []
    }

    private enum CodingKeys: String, CodingKey { case chatMessageHistory, messagesLimit, topic }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        history = try fields.decodeIfPresent([ChatMessage].self, forKey: .chatMessageHistory) ?? []
        messagesLimit = max(1, try fields.decodeIfPresent(Int.self, forKey: .messagesLimit) ?? 200)
        topic = try fields.decodeIfPresent(String.self, forKey: .topic) ?? "chat"
    }

    public func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(snapshot, forKey: .chatMessageHistory)
        try fields.encode(messagesLimit, forKey: .messagesLimit)
        try fields.encode(topic, forKey: .topic)
    }

    var snapshot: [ChatMessage] { lock.withLock { history } }

    func append(_ message: ChatMessage) -> Int {
        lock.withLock {
            history.append(message)
            if history.count > messagesLimit { history.removeFirst(history.count - messagesLimit) }
            return history.count
        }
    }

    public func messages(scopeID: String) -> ValueType {
        .list(snapshot.map { .object($0.messageObject(presentationScopeID: scopeID)) })
    }

    public func state(scopeID: String) -> ValueType {
        .object(state { $0.messageObject(presentationScopeID: scopeID) })
    }

    func state(render: (ChatMessage) -> Object) -> Object {
        let rows = snapshot
        return ["topic": .string(topic), "messagesLimit": .integer(messagesLimit),
                "messageCount": .integer(rows.count), "messages": .list(rows.map { .object(render($0)) })]
    }

    /// Pass the proven requester from the host's SET handler. Payload fields
    /// never select the sender, the feed origin or the event topic.
    public func send(_ payload: ValueType, requester: Identity, origin: String,
                     emit: (FlowElement) -> Void) -> ValueType {
        guard let message = message(from: payload, requester: requester, defaultFormat: "text/plain") else {
            return .string("error: invalid chat payload")
        }
        let count = append(message)
        let fields = message.messageObject(presentationScopeID: origin)
        publish(message, fields: fields, origin: origin, emit: emit)
        return .object(["status": .string("sent"), "message": .object(fields), "messageCount": .integer(count)])
    }

    func message(from payload: ValueType, requester: Identity, defaultFormat: String) -> ChatMessage? {
        switch payload {
        case .string(let content):
            let trimmed = content.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false else { return nil }
            return ChatMessage(
                owner: requester.publicIdentitySnapshot(),
                content: trimmed,
                contentType: defaultFormat,
                topic: topic
            )
        case .object(let object):
            let body = stringValue(object["content"]) ?? stringValue(object["body"]) ?? stringValue(object["text"])
            guard let body else { return nil }
            let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.isEmpty == false else { return nil }
            let requestedTopic = stringValue(object["topic"]) ?? topic
            let contentType = Self.normalizedContentType(
                from: stringValue(object["contentType"]) ?? stringValue(object["format"]) ?? defaultFormat
            )
            return ChatMessage(
                owner: requester.publicIdentitySnapshot(),
                content: trimmed,
                contentType: contentType,
                topic: requestedTopic
            )
        default:
            return nil
        }
    }

    private func stringValue(_ value: ValueType?) -> String? {
        switch value {
        case .string(let string):
            return string
        case .integer(let integer):
            return String(integer)
        case .number(let number):
            return String(number)
        case .float(let float):
            return String(float)
        case .bool(let bool):
            return bool ? "true" : "false"
        default:
            return nil
        }
    }

    static func normalizedContentType(from rawValue: String?) -> String {
        guard let rawValue else { return "text/plain" }
        let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch normalized {
        case "", "plain", "plaintext", "text", "text/plain":
            return "text/plain"
        case "markdown", "md", "text/markdown":
            return "text/markdown"
        default:
            return normalized.contains("/") ? normalized : "text/plain"
        }
    }

    func publish(_ message: ChatMessage, fields: Object, origin: String, emit: (FlowElement) -> Void) {
        var flowElement = FlowElement(
            id: message.id,
            title: "Chat message",
            content: .object(fields),
            properties: FlowElement.Properties(type: .event, contentType: .object)
        )
        flowElement.topic = "chat.message"
        flowElement.origin = origin
        emit(flowElement)
    }
}
