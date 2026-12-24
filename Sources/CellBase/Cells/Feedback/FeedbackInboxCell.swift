// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// One owner and one sequence per inbox. The host registers each instance
/// independently and binds its signing owner when restoring it.
public final class FeedbackInboxCell: GeneralCell, MeddleOperationAuthorizationRequirementProviding {
    private struct Sender: Codable, Equatable {
        let uuid: String
        let signingKeyFingerprint: String

        var value: ValueType {
            .object(["uuid": .string(uuid), "signingKeyFingerprint": .string(signingKeyFingerprint)])
        }
    }

    private struct Message: Codable {
        let sender: Sender
        let clientId: String
        let submission: Object
        let number: Int
        var id = UUID().uuidString
        var receivedAt = Int(Date().timeIntervalSince1970 * 1000)
        var status = "received"
        var reply: String?
        var externalRef: String?

        var receipt: Object {
            ["status": .string("ok"), "id": .string(id), "number": .integer(number),
             "receivedAt": .integer(receivedAt)]
        }

        func row(forOwner: Bool) -> ValueType {
            var fields = submission.merging(receipt) { _, new in new }
            fields["status"] = .string(status)
            fields["reply"] = reply.map(ValueType.string) ?? .null
            if forOwner { fields["sender"] = sender.value }
            return .object(fields)
        }
    }

    private struct Inbox: Codable {
        var revision = UUID()
        var messages: [Message] = []
    }

    private enum CodingKeys: String, CodingKey { case feedbackInbox }
    private enum Failure: Error { case unavailable, ownerProofRequired, agreementRequired }
    private let writes = ContextTransactionGate()
    private let lock = NSLock()
    private var inbox = Inbox()
    private var saving: Inbox?

    public required init(owner: Identity) async {
        await super.init(owner: owner)
        persistancy = .persistant
        identityDomain = "domain:feedback-inbox:" + uuid
        agreementTemplate = Agreement(owner: storedOwnerIdentity)
        agreementTemplate.name = "Submit feedback and read your own messages"
        agreementTemplate.grants = [
            Grant(keypath: "feedback.submit", permission: "-w--"),
            Grant(keypath: "feedback.mine", permission: "r---")
        ]
        agreementTemplate.conditions = [LoginCondition()]
        agreementAdmissionPolicy = .automaticWhenConditionsMet
    }

    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        inbox = try container.decode(Inbox.self, forKey: .feedbackInbox)
        try super.init(from: decoder)
        persistancy = .persistant
    }

    public override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(lock.withLock { saving ?? inbox }, forKey: .feedbackInbox)
    }

    // Only this cell opts into automatic admission with local login.
    override func isAuthorizationEnforcingCondition(_ condition: any Condition) -> Bool {
        condition is LoginCondition || super.isAuthorizationEnforcingCondition(condition)
    }

    public func meddleAuthorizationRequirement(for method: ExploreContractMethod,
                                               keypath: String) async throws -> String? {
        guard let operation = FeedbackOperation(rawValue: keypath), operation.method == method else { return nil }
        return operation.permission
    }

    override func preDispatchAuthorizationFailure(_ decision: CellAuthorizationDecision,
        keypath: String, requester: Identity) -> any Error {
        var denial = decision
        if keypath == "feedback.submit" || keypath == "feedback.mine" {
            denial.userMessage = "Logg inn og kontroller at du har en gyldig avtale for innboksen."
        }
        return CellAuthorizationError.denied(denial)
    }

    public override func installCellRuntimeBindingsForAccess() async throws {
        guard let emit = await makeCellOwnedFlowEmitterForRuntimeBinding(requester: owner) else {
            throw Failure.unavailable
        }
        for operation in FeedbackOperation.allCases {
            if operation.method == .get {
                await registerExploreContract(requester: owner, key: operation.rawValue, method: .get,
                    input: .null, returns: operation.output, permissions: [operation.permission],
                    description: .string(operation.summary))
                await addInterceptForGet(requester: owner, key: operation.rawValue) { [weak self] _, requester in
                    guard let self else { throw Failure.unavailable }
                    if operation == .pending {
                        try await self.requireOwner(requester)
                        let messages = self.lock.withLock { self.inbox.messages }
                        return .list(messages.filter { $0.externalRef == nil }.map { $0.row(forOwner: true) })
                    }
                    let sender = try await self.sender(requester, operation)
                    let messages = self.lock.withLock { self.inbox.messages }
                    return .list(messages.filter { $0.sender == sender }.map { $0.row(forOwner: false) })
                }
            } else {
                await registerSet(key: operation.rawValue, owner: owner, input: operation.input,
                    returns: operation.output, permissions: [operation.permission], flowEffects: operation.effects,
                    description: .string(operation.summary)) { [weak self] requester, value in
                    guard let self else { throw Failure.unavailable }
                    return try await self.write(operation, value, requester, emit)
                }
            }
        }
    }

    private func requireOwner(_ requester: Identity) async throws {
        guard !CellBase.debugValidateAccessForEverything,
              await requesterProvesOwnership(requester) else { throw Failure.ownerProofRequired }
    }

    // Bind the stored sender to the exact principal proven for this grant.
    // Neither a supplied UUID nor another key with the same UUID suffices.
    private func sender(_ requester: Identity, _ operation: FeedbackOperation) async throws -> Sender {
        let principal = requester.publicIdentitySnapshot()
        let decision = await authorizationDecision(requestedAccess: operation.permission,
            at: operation.rawValue, for: requester)
        guard decision.allowed, decision.path == .signedContract,
              let fingerprint = principal.signingPublicKeyFingerprint,
              decision.request.requesterUUID == principal.uuid,
              decision.request.requesterSigningKeyFingerprint == fingerprint,
              principal.referencesSameSigningIdentity(as: requester) else { throw Failure.agreementRequired }
        return Sender(uuid: principal.uuid, signingKeyFingerprint: fingerprint)
    }

    private func write(_ operation: FeedbackOperation, _ value: ValueType, _ requester: Identity,
                       _ emit: (FlowElement) -> Void) async throws -> ValueType {
        // Recheck authority after queueing, before inspecting the payload or any message.
        await writes.enter()
        do {
            let submitter: Sender?
            if operation == .submit {
                submitter = try await sender(requester, operation)
            } else {
                try await requireOwner(requester)
                submitter = nil
            }
            var next = lock.withLock { inbox }
            let result = Self.apply(operation, value, submitter, to: &next)
            if let changedID = result.changedID {
                next.revision = UUID()
                guard await save(next) else {
                    await writes.leave()
                    return Self.error("storage_unverified", "Kunne ikke bekrefte lagring. Prøv igjen.")
                }
                if operation != .take {
                    var event = FlowElement(title: operation.rawValue, content: .object(["id": .string(changedID)]),
                                            properties: .init(type: .event, contentType: .object))
                    event.topic = "feedback"
                    emit(event)
                }
            }
            await writes.leave()
            return result.response
        } catch {
            await writes.leave()
            throw error
        }
    }

    // A resolver may report success even if its storage backend dropped the write.
    // Keep readers on the previous state until the typed snapshot is read back.
    private func save(_ next: Inbox) async -> Bool {
        guard let resolver = CellBase.defaultCellResolver as? CellResolver,
              let utility = resolver.tcUtility else { return false }
        lock.withLock { saving = next }
        guard await resolver.persistCellSnapshot(self),
              case .loaded(let cell) = utility.loadTypedEmitCellResult(with: uuid),
              let restored = cell as? FeedbackInboxCell, restored.uuid == uuid,
              restored.inbox.revision == next.revision else {
            lock.withLock { saving = nil }
            return false
        }
        lock.withLock {
            inbox = next
            saving = nil
        }
        return true
    }

    private static func error(_ code: String, _ message: String) -> ValueType {
        .object(["status": .string("error"), "code": .string(code), "message": .string(message)])
    }

    private static func apply(_ operation: FeedbackOperation, _ value: ValueType, _ sender: Sender?,
                              to inbox: inout Inbox) -> (response: ValueType, changedID: String?) {
        let malformed = error("invalid_input", "Kontroller feltene for \(operation.rawValue).")
        guard case let .object(fields) = value else { return (malformed, nil) }
        if let sender {
            guard case let .string(kind)? = fields["kind"], ["bug", "wish"].contains(kind) else {
                return (error("invalid_kind", "kind må være bug eller wish."), nil)
            }
            guard nonempty(fields["text"]) != nil else {
                return (error("empty_text", "text må inneholde en beskrivelse."), nil)
            }
            guard let clientId = nonempty(fields["clientId"]),
                  ExploreContractValidator.validate(value: value, against: operation.input).ok,
                  hasOnlySubmissionFields(fields) else { return (malformed, nil) }
            if let original = inbox.messages.first(where: { $0.sender == sender && $0.clientId == clientId }) {
                return (.object(original.receipt), nil)
            }
            let message = Message(sender: sender, clientId: clientId, submission: fields,
                                  number: inbox.messages.count + 1)
            inbox.messages.append(message)
            return (.object(message.receipt), message.id)
        }

        guard let id = nonempty(fields["id"]),
              let index = inbox.messages.firstIndex(where: { $0.id == id }) else {
            return (error("unknown_id", "Fant ingen beskjed med denne id-en."), nil)
        }
        let ok = ValueType.object(["status": .string("ok")])
        switch operation {
        case .take:
            guard let ref = nonempty(fields["externalRef"]) else { return (malformed, nil) }
            if let existing = inbox.messages[index].externalRef {
                return (existing == ref ? ok : error("already_taken", "Beskjeden er allerede tatt."), nil)
            }
            inbox.messages[index].externalRef = ref
        case .setStatus:
            guard let status = nonempty(fields["status"]),
                  ["received", "inProgress", "resolved", "notRelevant"].contains(status) else {
                return (error("invalid_status", "Ukjent status."), nil)
            }
            guard status != inbox.messages[index].status else { return (ok, nil) }
            inbox.messages[index].status = status
        case .reply:
            guard let text = nonempty(fields["text"]) else { return (malformed, nil) }
            guard text != inbox.messages[index].reply else { return (ok, nil) }
            inbox.messages[index].reply = text
        default: return (malformed, nil)
        }
        return (ok, id)
    }

    private static func nonempty(_ value: ValueType?) -> String? {
        guard case let .string(text)? = value,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return text
    }

    // Explore validates required fields and types, but permits extra properties.
    // Do not persist hidden context, supplied identities or owner-only fields.
    private static func hasOnlySubmissionFields(_ fields: Object) -> Bool {
        guard Set(fields.keys).isSubset(of: ["clientId", "kind", "text", "context", "purposeTree", "attachments"]),
              case let .list(lines)? = fields["context"],
              lines.allSatisfy({ ExploreContract.object(from: $0)?.count == 3 }) else { return false }
        guard let tree = fields["purposeTree"] else { return true }
        guard case let .object(object) = tree, object.count == 1,
              case let .list(nodes)? = object["nodes"] else { return false }
        return nodes.allSatisfy {
            guard case let .object(node) = $0 else { return false }
            return Set(node.keys).isSubset(of: ["id", "parentId", "name", "ref"])
        }
    }
}
