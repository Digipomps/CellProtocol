// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

enum FeedbackOperation: String, CaseIterable {
    case submit = "feedback.submit"
    case mine = "feedback.mine"
    case pending = "feedback.pending"
    case take = "feedback.take"
    case setStatus = "feedback.setStatus"
    case reply = "feedback.reply"

    var method: ExploreContractMethod { self == .mine || self == .pending ? .get : .set }
    var permission: String { method == .get ? "r---" : "-w--" }

    var summary: String {
        switch self {
        case .submit: return "Submit a bug or wish once per sender and clientId."
        case .mine: return "Read only the signed-in sender's messages, status and reply."
        case .pending: return "Owner only. List messages without an external reference."
        case .take: return "Owner only. Link a message to its external reference."
        case .setStatus: return "Owner only. Update the status visible to the sender."
        case .reply: return "Owner only. Set the reply visible to the sender."
        }
    }

    private static let string = ExploreContract.schema(type: "string")
    private static let integer = ExploreContract.schema(type: "integer")
    private static let status = ExploreContract.schema(
        type: "string", description: "received, inProgress, resolved or notRelevant")
    private static let context = ExploreContract.objectSchema(
        properties: ["key": string, "label": string, "value": string],
        requiredKeys: ["key", "label", "value"])
    private static let node = ExploreContract.objectSchema(
        properties: ["id": string, "parentId": string, "name": string, "ref": string],
        requiredKeys: ["id", "name"])
    private static let submission: Object = [
        "clientId": string, "kind": ExploreContract.schema(type: "string", description: "bug or wish"),
        "text": string, "context": ExploreContract.listSchema(item: context),
        "purposeTree": ExploreContract.objectSchema(
            properties: ["nodes": ExploreContract.listSchema(item: node)], requiredKeys: ["nodes"]),
        "attachments": ExploreContract.listSchema(item: string)
    ]
    private static let required = ["clientId", "kind", "text", "context"]
    private static let receipt: Object = [
        "status": string, "id": string, "number": integer,
        "receivedAt": ExploreContract.schema(type: "integer", description: "Unix time in milliseconds")
    ]

    var input: ValueType {
        switch self {
        case .mine, .pending: return .null
        case .submit: return ExploreContract.objectSchema(properties: Self.submission, requiredKeys: Self.required)
        case .take: return Self.action("externalRef", Self.string)
        case .setStatus: return Self.action("status", Self.status)
        case .reply: return Self.action("text", Self.string)
        }
    }

    private static func action(_ key: String, _ schema: ValueType) -> ValueType {
        ExploreContract.objectSchema(properties: ["id": string, key: schema], requiredKeys: ["id", key])
    }

    var output: ValueType {
        if method == .get {
            var fields = Self.submission.merging(Self.receipt) { _, new in new }
            fields["status"] = Self.status
            fields["reply"] = ExploreContract.oneOfSchema(options: [Self.string, .null])
            var required = Self.required + ["id", "number", "receivedAt", "status", "reply"]
            if self == .pending {
                fields["sender"] = ExploreContract.objectSchema(
                    properties: ["uuid": Self.string, "signingKeyFingerprint": Self.string],
                    requiredKeys: ["uuid", "signingKeyFingerprint"])
                required.append("sender")
            }
            return ExploreContract.listSchema(item: ExploreContract.objectSchema(
                properties: fields, requiredKeys: required))
        }
        let success = self == .submit ? Self.receipt : ["status": Self.string]
        return ExploreContract.oneOfSchema(options: [
            ExploreContract.objectSchema(properties: success, requiredKeys: success.keys.sorted()),
            ExploreContract.objectSchema(properties: [
                "status": Self.string, "code": Self.string, "message": Self.string
            ], requiredKeys: ["status", "code", "message"])
        ])
    }

    var effects: [ValueType] {
        switch self {
        case .submit, .setStatus, .reply:
            return [ExploreContract.flowEffect(trigger: .set, topic: "feedback", contentType: "object")]
        default: return []
        }
    }
}
