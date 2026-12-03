// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The keys of the node directory, `cell:///Groups`, reference label `groups`.
//
// Three kinds of caller, three ways in:
// - anyone who proves control of a key reads `admission.admitted` and
//   `identity.describe`, before any Agreement;
// - an admitted person reads their own groups, the policy and the head, and
//   holds a receipt against the ledger, through the directory's Agreement
//   template (its one condition is `admission.admitted`); while creation is
//   open the same template grants `create.*`, and admission then needs the
//   node owner's approval;
// - the node owner, who owns this cell, declares, opens genesis windows,
//   stops and resumes, and lists trust, on the proof of the owner's own key.
//   A contract, a linked identity or a cell-specific rule does not pass.
//
// Every write goes through the host and the node ledger. Nothing here holds
// state of its own beside the ledger.

/// Keys of the node directory. Reference label `groups`.
public enum GroupDirectoryContract {
    public static let label = "groups"

    // Open, with proof of key control.
    public static let admission = "admission.admitted"
    public static let describeIdentity = "identity.describe"

    // Granted by the template.
    public static let mine = "groups.mine"
    public static let policy = "groups.policy"
    public static let head = "groups.head"
    public static let verify = "groups.verify"

    // Granted by the template while creation is open.
    public static let createPrepare = "create.prepare"
    public static let createConfirm = "create.confirm"
    public static let createCancel = "create.cancel"

    // The node owner's own proof.
    public static let declarePrepare = "declare.prepare"
    public static let declareConfirm = "declare.confirm"
    public static let genesisOpen = "genesis.open"
    public static let operateState = "operate.state"
    public static let operateStop = "operate.stop"
    public static let operateResume = "operate.resume"
    public static let trustList = "trust.list"

    public static let openKeys: [String] = [admission, describeIdentity]
    public static let readKeys: [String] = [mine, policy, head]
    public static let writeKeys: [String] = [verify]
    public static let creationKeys: [String] = [createPrepare, createConfirm, createCancel]
    public static let nodeOwnerReads: [String] = [operateState]
    public static let nodeOwnerWrites: [String] = [
        declarePrepare, declareConfirm, genesisOpen, operateStop, operateResume, trustList,
    ]
}

extension GroupDirectoryCell {
    /// Payload and answer fields.
    public enum Field {
        public static let anchorID = "anchorID"
        public static let slug = "slug"
        public static let displayName = "displayName"
        public static let ownershipTemplateID = "ownershipTemplateID"
        public static let founders = "founders"
        public static let credentialType = "credentialType"
        public static let timeZoneID = "timeZoneID"
        public static let definitionJSON = "definitionJSON"
        public static let definitionHash = "definitionHash"
        public static let sealHash = "sealHash"
        public static let groupEndpoint = "groupEndpoint"
        public static let vaultEndpoint = "vaultEndpoint"
        public static let status = "status"
        public static let refusal = "refusal"
        public static let trustTier = "trustTier"
        public static let receiptJSON = "receiptJSON"
        public static let groups = "groups"
        public static let verdict = "verdict"
        public static let creation = "creation"
        public static let maxGroupsPerCreator = "maxGroupsPerCreator"
        public static let keyDurability = "keyDurability"
        public static let sequence = "sequence"
        public static let headJSON = "headJSON"
        public static let genesisOpenUntil = "genesisOpenUntil"
        public static let reason = "reason"
        public static let stopped = "stopped"
        public static let recorded = "recorded"
        public static let stoppedAt = "stoppedAt"
        public static let configuredStop = "configuredStop"
        public static let contextID = "contextID"
        public static let claimPath = "claimPath"
        public static let expectedValue = "expectedValue"
        public static let requireRevocationCheck = "requireRevocationCheck"
        public static let maximumCredentialAgeSeconds = "maximumCredentialAgeSeconds"
        public static let issuerDID = "issuerDID"
        public static let policyWritten = "policyWritten"
        public static let challenge = "challenge"
        public static let evidenceJSON = "evidenceJSON"
        public static let reservationExpiresAt = "reservationExpiresAt"
        public static let summary = "summary"
        public static let released = "released"
        public static let testHost = "testHost"
    }

    /// The template's only condition: the directory's own answer to "does
    /// this requester prove control of its key".
    static let admissionCondition = LookupCondition(
        keypath: "target.\(GroupDirectoryContract.admission)",
        expectedValue: .bool(true)
    )

    /// What a created group's summary says about trust.
    static let creationSummary =
        "Nobody trusts this group until a node owner lists it for a context."

    static let nodeOwnerMutationAccess = "-w-s"

    // MARK: Template

    /// Under `.closed` an admitted person reads and verifies, and admission
    /// is automatic on proof of key control. While creation is open the
    /// template also grants `create.*`, and every admission needs the node
    /// owner's approval (`addAgreement(_:for:authorizedBy:)` with the node
    /// owner). `.credential` is admitted the same way: no issuer of a
    /// creator credential is listed by this delivery, so automatic
    /// admission on one is not offered.
    func applyTemplate(creation: GroupCreationPolicy) {
        agreementAdmissionPolicy = Self.admissionPolicy(creation: creation)
        agreementTemplate.conditions = [Self.admissionCondition]
        agreementTemplate.grants = Self.templateGrants(creation: creation)
    }

    /// How a request for the directory's contract is admitted under
    /// `creation`.
    static func admissionPolicy(creation: GroupCreationPolicy) -> AgreementAdmissionPolicy {
        creation.isClosed ? .automaticWhenConditionsMet : .ownerApprovalRequired
    }

    /// The grants of the directory's template under `creation`: the read
    /// keys, `groups.verify`, and the creation keys only while creation is
    /// open. The node owner's keys are never granted.
    static func templateGrants(creation: GroupCreationPolicy) -> [Grant] {
        var grants: [Grant] = []
        for key in GroupDirectoryContract.readKeys {
            grants.append(Grant("Read \(key) of the node directory", keypath: key, permission: "r---"))
        }
        var writes = GroupDirectoryContract.writeKeys
        if creation.isClosed == false {
            writes += GroupDirectoryContract.creationKeys
        }
        for key in writes {
            grants.append(Grant("Act through \(key) of the node directory", keypath: key, permission: "-w--"))
        }
        return grants
    }

    /// Registers every key. Until a host attaches, the template grants
    /// nothing and every key answers `directory_not_bound`.
    func installDirectoryBindings() async {
        let owner = storedOwnerIdentity
        if let host {
            applyTemplate(creation: host.adapters.creation)
        } else {
            agreementAdmissionPolicy = .ownerApprovalRequired
            agreementTemplate.conditions = [Self.admissionCondition]
            agreementTemplate.grants = []
        }
        // An identity linked to the node owner does not pass as the owner
        // here: `isNodeOwner` refuses a linked-identity proof and any key
        // but the host's. The node owner is not marked as an organization in
        // the process-wide link registry: that would take the owner's links
        // from every other cell the owner owns.
        await setupKeys(owner: owner)
    }

    // MARK: Access

    public func meddleAuthorizationRequirement(
        for method: ExploreContractMethod,
        keypath: String
    ) async throws -> String? {
        method == .set && GroupDirectoryContract.nodeOwnerWrites.contains(keypath) ? Self.nodeOwnerMutationAccess : nil
    }

    /// Open before an Agreement exists: the probe the template's condition
    /// reads, and the requester's own descriptor.
    func isOpenKey(_ requestedAccess: String, at keypath: String) -> Bool {
        requestedAccess == "r---" && GroupDirectoryContract.openKeys.contains(keypath)
    }

    private func boundHost() throws -> GroupEntityHost {
        guard let host else { throw GroupDirectoryError.notBound }
        return host
    }

    /// True only for the node owner's own proof of key control, on the key
    /// the host was made with.
    func isNodeOwner(_ access: String, at key: String, for requester: Identity) async -> Bool {
        guard let host else { return false }
        let decision = await authorizationDecision(requestedAccess: access, at: key, for: requester)
        guard decision.allowed, decision.path == .ownerProof,
              decision.reasonCode != "linked_identity_proof",
              let presented = try? IdentityLinkProtocolService.descriptor(for: requester),
              GroupKeyMaterial.same(presented, host.nodeOwnerKey) else {
            return false
        }
        return true
    }

    /// True only for a requester acting through a signed contract who proves
    /// control of its key. The node owner's own proof does not pass here: the
    /// node owner is nobody's group member by owning the node.
    private func isAdmitted(_ access: String, at key: String, for requester: Identity) async -> Bool {
        let decision = await authorizationDecision(requestedAccess: access, at: key, for: requester)
        guard decision.allowed, decision.path == .signedContract else { return false }
        return await verifyRequesterIdentityControl(requester)
    }

    private func denied(_ key: String, _ requester: Identity, _ code: String) -> CellAuthorizationError {
        .denied(CellAuthorizationDecision(
            allowed: false,
            path: .deniedNoGrant,
            reason: "Not allowed at \(key)",
            request: CellAuthorizationRequest(
                cellUUID: uuid, identityDomain: identityDomain, keypath: key,
                requestedAccess: "-w--", requester: requester),
            reasonCode: code
        ))
    }

    // MARK: Keys

    private func registerGet(
        _ owner: Identity, _ key: String, returns: ValueType, _ description: String,
        _ body: @escaping @Sendable (GroupDirectoryCell, Identity) async throws -> ValueType
    ) async {
        await registerExploreContract(
            requester: owner, key: key, method: .get, returns: returns,
            permissions: ["r---"], description: .string(description))
        await addInterceptForGet(requester: owner, key: key) { [weak self] _, requester in
            guard let self else { return .string("failure") }
            return try await body(self, requester)
        }
    }

    private func registerSet(
        _ owner: Identity, _ key: String, input: ValueType, returns: ValueType, permission: String,
        _ description: String,
        _ body: @escaping @Sendable (GroupDirectoryCell, Object, Identity) async throws -> ValueType
    ) async {
        await registerExploreContract(
            requester: owner, key: key, method: .set, input: input, returns: returns,
            permissions: [permission], description: .string(description))
        await addInterceptForSet(requester: owner, key: key) { [weak self] _, payload, requester in
            guard let self else { return .null }
            guard case .object(let object) = payload else { throw GroupDirectoryError.invalidPayload }
            return try await body(self, object, requester)
        }
    }

    private func setupKeys(owner: Identity) async {
        await registerGet(owner, GroupDirectoryContract.admission, returns: ExploreContract.schema(type: "bool"),
                          "True when the requester proves control of its key.") { cell, requester in
            .bool(await cell.verifyRequesterIdentityControl(requester))
        }
        await registerGet(owner, GroupDirectoryContract.describeIdentity, returns: Self.descriptorSchema,
                          "The requester's own public descriptor, after proof of key control. Nothing else.") { cell, requester in
            guard let presented = try? IdentityLinkProtocolService.descriptor(for: requester),
                  await cell.verifyRequesterIdentityControl(requester) else {
                return .string("denied")
            }
            return GroupEntityCell.descriptorValue(presented)
        }

        // Admitted readers.
        await registerGet(owner, GroupDirectoryContract.mine, returns: Self.mineSchema,
                          "The requester's own groups. Never anybody else's. Agreement required.") { cell, requester in
            try await cell.admittedRead(GroupDirectoryContract.mine, requester) { host, presented in
                let rows = await host.groups(of: presented)
                return .object([Field.groups: .list(rows.map(Self.rowValue))])
            }
        }
        await registerGet(owner, GroupDirectoryContract.policy, returns: Self.policySchema,
                          "The creation policy and the ledger's trust tier. Agreement required.") { cell, requester in
            try await cell.admittedRead(GroupDirectoryContract.policy, requester) { host, _ in
                Self.policyValue(host)
            }
        }
        await registerGet(owner, GroupDirectoryContract.head, returns: Self.headSchema,
                          "The ledger head the node owner signed. Agreement required.") { cell, requester in
            try await cell.admittedRead(GroupDirectoryContract.head, requester) { host, _ in
                let (_, view) = try await host.directoryLedger()
                return .object([
                    Field.sequence: .integer(Int(view.head.sequence)),
                    Field.headJSON: .data(try Self.json(view.head)),
                ])
            }
        }
        await registerSet(owner, GroupDirectoryContract.verify,
                          input: ExploreContract.objectSchema(
                            properties: [Field.receiptJSON: ExploreContract.schema(type: "data")],
                            requiredKeys: [Field.receiptJSON]),
                          returns: ExploreContract.objectSchema(
                            properties: [Field.verdict: ExploreContract.schema(type: "string")],
                            requiredKeys: [Field.verdict]),
                          permission: "-w--",
                          "Holds a founder's receipt against the live ledger: valid, mismatch, truncated or invalid. Agreement required.") { cell, payload, requester in
            try await cell.admittedWrite(GroupDirectoryContract.verify, requester) { host, _ in
                guard case .data(let json)? = payload[Field.receiptJSON],
                      let receipt = try? JSONDecoder().decode(GroupFoundingReceipt.self, from: json) else {
                    throw GroupDirectoryError.invalidPayload
                }
                return .object([Field.verdict: .string(try await host.verify(receipt).rawValue)])
            }
        }

        await setupCreationKeys(owner: owner)
        await setupNodeOwnerKeys(owner: owner)
    }

    private func admittedRead(
        _ key: String, _ requester: Identity,
        _ body: (GroupEntityHost, IdentityPublicKeyDescriptor) async throws -> ValueType
    ) async throws -> ValueType {
        let host = try boundHost()
        guard await isAdmitted("r---", at: key, for: requester),
              let presented = try? IdentityLinkProtocolService.descriptor(for: requester) else {
            throw denied(key, requester, "agreement_required")
        }
        return try await body(host, presented)
    }

    private func admittedWrite(
        _ key: String, _ requester: Identity,
        _ body: (GroupEntityHost, IdentityPublicKeyDescriptor) async throws -> ValueType
    ) async throws -> ValueType {
        let host = try boundHost()
        guard await isAdmitted("-w--", at: key, for: requester),
              let presented = try? IdentityLinkProtocolService.descriptor(for: requester) else {
            throw denied(key, requester, "agreement_required")
        }
        return try await body(host, presented)
    }

    private func nodeOwnerAct(
        _ key: String, _ access: String, _ requester: Identity,
        _ body: (GroupEntityHost) async throws -> ValueType
    ) async throws -> ValueType {
        let host = try boundHost()
        guard await isNodeOwner(access, at: key, for: requester) else {
            throw denied(key, requester, GroupDirectoryError.nodeOwnerRequired.reasonCode)
        }
        return try await body(host)
    }

    // MARK: Creation

    private func setupCreationKeys(owner: Identity) async {
        await registerSet(owner, GroupDirectoryContract.createPrepare,
                          input: ExploreContract.objectSchema(properties: [
                            Field.displayName: ExploreContract.schema(type: "string"),
                            Field.slug: ExploreContract.schema(type: "string", description: "The group's anchor is entity:g-<slug>."),
                            Field.ownershipTemplateID: ExploreContract.schema(type: "string"),
                          ], requiredKeys: [Field.displayName, Field.slug]),
                          returns: Self.createdSchema, permission: "-w--",
                          "Reserves a new group with the requester as its founder and returns the seal and the challenge to confirm with. Only while creation is open.") { cell, payload, requester in
            try await cell.creationAct(GroupDirectoryContract.createPrepare, requester) { host, presented in
                let prepared = try await host.prepareCreation(
                    displayName: try Self.text(payload, Field.displayName),
                    slug: try Self.text(payload, Field.slug),
                    ownershipTemplateID: (try? Self.text(payload, Field.ownershipTemplateID))
                        ?? OwnershipAgreement.oneAlone.templateID,
                    creator: presented)
                let definition = prepared.definition
                return .object([
                    Field.anchorID: .string(definition.anchor.id),
                    Field.sealHash: .data(prepared.sealHash),
                    Field.challenge: .data(prepared.challenge),
                    Field.reservationExpiresAt: .string(prepared.reservationExpiresAt),
                    Field.trustTier: .string(host.adapters.ledgerAnchoring.ledgerTier.rawValue),
                    Field.summary: .string(Self.creationSummary),
                ])
            }
        }
        await registerSet(owner, GroupDirectoryContract.createConfirm,
                          input: ExploreContract.objectSchema(properties: [
                            Field.anchorID: ExploreContract.schema(type: "string"),
                            Field.sealHash: ExploreContract.schema(type: "data"),
                            Field.evidenceJSON: ExploreContract.schema(type: "data"),
                          ], requiredKeys: [Field.anchorID, Field.sealHash, Field.evidenceJSON]),
                          returns: Self.groupResultSchema, permission: "-w--",
                          "Confirms a reservation with a fresh authentication, builds the group's cells and founds it. Only while creation is open.") { cell, payload, requester in
            try await cell.creationAct(GroupDirectoryContract.createConfirm, requester) { host, _ in
                let anchor = try Self.anchor(payload)
                guard case .data(let sealHash)? = payload[Field.sealHash],
                      case .data(let json)? = payload[Field.evidenceJSON],
                      let evidence = try? JSONDecoder().decode(IdentityLinkFreshAuthEvidence.self, from: json) else {
                    throw GroupDirectoryError.invalidPayload
                }
                let definition = try await host.confirmCreation(
                    anchor: anchor, sealHash: sealHash, evidence: evidence, creator: requester)
                return await Self.groupResult(host, definition)
            }
        }
        await registerSet(owner, GroupDirectoryContract.createCancel,
                          input: ExploreContract.objectSchema(
                            properties: [Field.anchorID: ExploreContract.schema(type: "string")],
                            requiredKeys: [Field.anchorID]),
                          returns: ExploreContract.objectSchema(properties: [
                            Field.anchorID: ExploreContract.schema(type: "string"),
                            Field.released: ExploreContract.schema(type: "bool"),
                          ]), permission: "-w--",
                          "Gives the requester's own reservation back. Only before its cells exist.") { cell, payload, requester in
            try await cell.creationAct(GroupDirectoryContract.createCancel, requester) { host, presented in
                let anchor = try Self.anchor(payload)
                try await host.cancelCreation(anchor: anchor, creator: presented)
                return .object([Field.anchorID: .string(anchor.id), Field.released: .bool(true)])
            }
        }
    }

    /// A creation key: refused while creation is closed, whatever the
    /// caller holds, and otherwise only through the template's contract.
    private func creationAct(
        _ key: String, _ requester: Identity,
        _ body: (GroupEntityHost, IdentityPublicKeyDescriptor) async throws -> ValueType
    ) async throws -> ValueType {
        let host = try boundHost()
        if host.adapters.creation.isClosed {
            throw GroupDirectoryError(.creationClosed)
        }
        return try await admittedWrite(key, requester, body)
    }

    // MARK: Node owner

    private func setupNodeOwnerKeys(owner: Identity) async {
        await registerSet(owner, GroupDirectoryContract.declarePrepare,
                          input: ExploreContract.objectSchema(properties: [
                            Field.slug: ExploreContract.schema(type: "string"),
                            Field.displayName: ExploreContract.schema(type: "string"),
                            Field.ownershipTemplateID: ExploreContract.schema(type: "string"),
                            Field.founders: ExploreContract.listSchema(item: Self.descriptorSchema),
                            Field.credentialType: ExploreContract.schema(type: "string"),
                            Field.timeZoneID: ExploreContract.schema(type: "string"),
                          ], requiredKeys: [Field.slug, Field.displayName, Field.ownershipTemplateID, Field.founders]),
                          returns: Self.preparedSchema, permission: Self.nodeOwnerMutationAccess,
                          "Makes the two identities of a new group and returns its finished definition. Nothing is declared yet. Node owner only.") { cell, payload, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.declarePrepare, Self.nodeOwnerMutationAccess, requester) { host in
                guard case .list(let items)? = payload[Field.founders] else { throw GroupDirectoryError.invalidPayload }
                var founders: [IdentityPublicKeyDescriptor] = []
                for item in items {
                    guard let founder = try? GroupEntityCell.descriptor(["founder": item], "founder") else {
                        throw GroupDirectoryError.invalidPayload
                    }
                    founders.append(founder)
                }
                var request = GroupDeclarationRequest(
                    slug: try Self.text(payload, Field.slug),
                    displayName: try Self.text(payload, Field.displayName),
                    ownershipTemplateID: try Self.text(payload, Field.ownershipTemplateID),
                    founders: founders)
                if let credentialType = try? Self.text(payload, Field.credentialType) {
                    request.credentialType = credentialType
                }
                if let timeZoneID = try? Self.text(payload, Field.timeZoneID) {
                    request.timeZoneID = timeZoneID
                }
                let definition = try await host.prepareDeclared(request)
                return .object([
                    Field.anchorID: .string(definition.anchor.id),
                    Field.definitionJSON: .data(try definition.canonicalFileData()),
                    Field.definitionHash: .data(try definition.definitionHash()),
                    Field.sealHash: .data(try definition.expectedSealHash()),
                    Field.groupEndpoint: .string(definition.names.groupEndpoint),
                    Field.vaultEndpoint: .string(definition.names.vaultEndpoint),
                ])
            }
        }
        await registerSet(owner, GroupDirectoryContract.declareConfirm,
                          input: ExploreContract.objectSchema(
                            properties: [Field.definitionJSON: ExploreContract.schema(type: "data")],
                            requiredKeys: [Field.definitionJSON]),
                          returns: Self.groupResultSchema, permission: Self.nodeOwnerMutationAccess,
                          "Declares the group in the node ledger, opens its genesis window and starts it, without a restart. Node owner only.") { cell, payload, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.declareConfirm, Self.nodeOwnerMutationAccess, requester) { host in
                guard case .data(let json)? = payload[Field.definitionJSON],
                      let definition = try? GroupDefinition.decodeRecorded(json) else {
                    throw GroupDirectoryError.invalidDefinition
                }
                _ = try await host.declareThrowing(definition)
                return await Self.groupResult(host, definition)
            }
        }
        await registerSet(owner, GroupDirectoryContract.genesisOpen,
                          input: ExploreContract.objectSchema(
                            properties: [Field.anchorID: ExploreContract.schema(type: "string")],
                            requiredKeys: [Field.anchorID]),
                          returns: Self.groupResultSchema, permission: Self.nodeOwnerMutationAccess,
                          "Opens a group's genesis window for 24 hours, as a ledger record. Only before its cells exist. Node owner only.") { cell, payload, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.genesisOpen, Self.nodeOwnerMutationAccess, requester) { host in
                let anchor = try Self.anchor(payload)
                try await host.openGenesis(for: anchor)
                guard let definition = host.entry(for: anchor)?.definition else {
                    throw GroupDirectoryError(.notRegistered)
                }
                return await Self.groupResult(host, definition)
            }
        }
        await registerGet(owner, GroupDirectoryContract.operateState, returns: Self.operateListSchema,
                          "How every group on the node stands, and whether it is stopped. Node owner only.") { cell, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.operateState, "r---", requester) { host in
                var rows: [ValueType] = []
                for anchor in host.resolver.groupTable.anchors {
                    guard let entry = host.entry(for: anchor) else { continue }
                    let status = await host.status(of: anchor) ?? .refused(.notRegistered)
                    rows.append(.object([
                        Field.anchorID: .string(anchor.id),
                        Field.displayName: .string(entry.definition.displayName),
                        Field.status: .string(status.directoryText),
                        Field.refusal: status.refusalCode.map { .string($0.rawValue) } ?? .null,
                        Field.stopped: .bool(entry.state.stop != nil || entry.state.configuredStop != nil),
                        Field.recorded: .bool(entry.state.stop != nil),
                        Field.configuredStop: .bool(entry.state.configuredStop != nil),
                        Field.trustTier: .string(host.adapters.ledgerAnchoring.tier(for: entry.definition.trust).rawValue),
                        Field.groupEndpoint: .string(entry.definition.names.groupEndpoint),
                    ]))
                }
                return .object([Field.groups: .list(rows)])
            }
        }
        await registerSet(owner, GroupDirectoryContract.operateStop,
                          input: ExploreContract.objectSchema(properties: [
                            Field.anchorID: ExploreContract.schema(type: "string"),
                            Field.reason: ExploreContract.schema(type: "string", description: "8 to 512 characters."),
                          ], requiredKeys: [Field.anchorID, Field.reason]),
                          returns: Self.operateSchema, permission: Self.nodeOwnerMutationAccess,
                          "Stops one group. The stop is written to the node ledger before it takes effect. Node owner only.") { cell, payload, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.operateStop, Self.nodeOwnerMutationAccess, requester) { host in
                let anchor = try Self.anchor(payload)
                let reason = try Self.text(payload, Field.reason)
                return try await Self.operate(anchor) {
                    try await GroupOperatorControl(host: host).stop(anchor, reason: reason, as: requester)
                }
            }
        }
        await registerSet(owner, GroupDirectoryContract.operateResume,
                          input: ExploreContract.objectSchema(
                            properties: [Field.anchorID: ExploreContract.schema(type: "string")],
                            requiredKeys: [Field.anchorID]),
                          returns: Self.operateSchema, permission: Self.nodeOwnerMutationAccess,
                          "Lifts the stop the node ledger holds for one group. A stop the configuration holds stays. Node owner only.") { cell, payload, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.operateResume, Self.nodeOwnerMutationAccess, requester) { host in
                let anchor = try Self.anchor(payload)
                return try await Self.operate(anchor) {
                    try await GroupOperatorControl(host: host).resume(anchor, as: requester)
                }
            }
        }
        await registerSet(owner, GroupDirectoryContract.trustList,
                          input: ExploreContract.objectSchema(properties: [
                            Field.anchorID: ExploreContract.schema(type: "string"),
                            Field.contextID: ExploreContract.schema(type: "string"),
                            Field.claimPath: ExploreContract.schema(type: "string"),
                            Field.expectedValue: ExploreContract.schema(type: "string"),
                            Field.requireRevocationCheck: ExploreContract.schema(type: "bool"),
                            Field.maximumCredentialAgeSeconds: ExploreContract.schema(type: "float"),
                          ], requiredKeys: [Field.anchorID, Field.contextID, Field.claimPath, Field.expectedValue]),
                          returns: ExploreContract.objectSchema(properties: [
                            Field.anchorID: ExploreContract.schema(type: "string"),
                            Field.issuerDID: ExploreContract.schema(type: "string"),
                            Field.contextID: ExploreContract.schema(type: "string"),
                            Field.policyWritten: ExploreContract.schema(type: "bool"),
                          ]), permission: Self.nodeOwnerMutationAccess,
                          "Lists one group's issuer as trusted for one consumer context in the node's TrustedIssuers. Other contexts stay as they are. Node owner only.") { cell, payload, requester in
            try await cell.nodeOwnerAct(GroupDirectoryContract.trustList, Self.nodeOwnerMutationAccess, requester) { host in
                let anchor = try Self.anchor(payload)
                var requireRevocationCheck = true
                if let value = payload[Field.requireRevocationCheck] {
                    guard case .bool(let flag) = value else { throw GroupDirectoryError.invalidPayload }
                    requireRevocationCheck = flag
                }
                var maximumAge: Double = 366 * 24 * 60 * 60
                switch payload[Field.maximumCredentialAgeSeconds] {
                case nil: break
                case .integer(let value)?: maximumAge = Double(value)
                case .float(let value)?: maximumAge = value
                default: throw GroupDirectoryError.invalidPayload
                }
                let listing = try await host.listTrust(for: anchor, context: GroupTrustContext(
                    contextID: try Self.text(payload, Field.contextID),
                    claimPath: try Self.text(payload, Field.claimPath),
                    expectedValue: try Self.rawText(payload, Field.expectedValue),
                    requireRevocationCheck: requireRevocationCheck,
                    maximumCredentialAgeSeconds: maximumAge))
                return .object([
                    Field.anchorID: .string(anchor.id),
                    Field.issuerDID: .string(listing.issuerDID),
                    Field.contextID: .string(listing.contextID),
                    Field.policyWritten: .bool(listing.policyWritten),
                ])
            }
        }
    }

    private static func operate(
        _ anchor: GroupAnchor, _ body: () async throws -> GroupOperatorState
    ) async throws -> ValueType {
        let state: GroupOperatorState
        do {
            state = try await body()
        } catch let error as GroupOperatorControlError {
            switch error {
            case .notRegistered: throw GroupDirectoryError(.notRegistered)
            case .vaultUnavailable: throw GroupDirectoryError("vault_unavailable")
            case .agreementRejected: throw GroupDirectoryError.nodeOwnerRequired
            case .reasonInvalid: throw GroupDirectoryError.invalidPayload
            case .refused(let code): throw GroupDirectoryError(code)
            }
        }
        return .object([
            Field.anchorID: .string(anchor.id),
            Field.stopped: .bool(state.stopped),
            Field.recorded: .bool(state.recorded),
            Field.stoppedAt: state.stoppedAt.map(ValueType.string) ?? .null,
            Field.refusal: state.refusal.map(ValueType.string) ?? .null,
        ])
    }

    // MARK: Values

    private static func text(_ payload: Object, _ key: String) throws -> String {
        guard case .string(let raw)? = payload[key] else { throw GroupDirectoryError.invalidPayload }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty == false else { throw GroupDirectoryError.invalidPayload }
        return trimmed
    }

    /// The value as given, not trimmed: a claim value is compared byte for
    /// byte, so padding must reach the check and be refused there.
    private static func rawText(_ payload: Object, _ key: String) throws -> String {
        guard case .string(let raw)? = payload[key], raw.isEmpty == false else {
            throw GroupDirectoryError.invalidPayload
        }
        return raw
    }

    private static func anchor(_ payload: Object) throws -> GroupAnchor {
        guard let anchor = try? GroupAnchor(validating: try text(payload, Field.anchorID)) else {
            throw GroupDirectoryError.invalidPayload
        }
        return anchor
    }

    private static func json<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func rowValue(_ row: GroupDirectoryRow) -> ValueType {
        .object([
            Field.anchorID: .string(row.anchor.id),
            Field.displayName: .string(row.displayName),
            Field.groupEndpoint: .string(row.groupEndpoint),
            Field.vaultEndpoint: .string(row.vaultEndpoint),
            Field.status: .string(row.status),
            Field.refusal: row.refusal.map { .string($0.rawValue) } ?? .null,
            Field.trustTier: .string(row.trustTier.rawValue),
            Field.receiptJSON: row.receipt.flatMap { try? json($0) }.map(ValueType.data) ?? .null,
        ])
    }

    private static func policyValue(_ host: GroupEntityHost) -> ValueType {
        let creation: String
        switch host.adapters.creation {
        case .closed: creation = "closed"
        case .nodeOwnerApproval: creation = "node_owner_approval"
        case .credential: creation = "credential"
        }
        var object: Object = [
            Field.creation: .string(creation),
            Field.maxGroupsPerCreator: host.adapters.creation.maximumGroupsPerCreator.map(ValueType.integer) ?? .null,
            Field.trustTier: .string(host.adapters.ledgerAnchoring.ledgerTier.rawValue),
            Field.keyDurability: .string(host.adapters.custody.durability.rawValue),
        ]
        if host.context.isTestHost {
            object[Field.testHost] = .bool(true)
        }
        return .object(object)
    }

    private static func groupResult(_ host: GroupEntityHost, _ definition: GroupDefinition) async -> ValueType {
        let status = await host.status(of: definition.anchor) ?? .refused(.notRegistered)
        var object: Object = [
            Field.anchorID: .string(definition.anchor.id),
            Field.status: .string(status.directoryText),
            Field.refusal: status.refusalCode.map { .string($0.rawValue) } ?? .null,
            Field.groupEndpoint: .string(definition.names.groupEndpoint),
            Field.vaultEndpoint: .string(definition.names.vaultEndpoint),
            Field.trustTier: .string(host.adapters.ledgerAnchoring.tier(for: definition.trust).rawValue),
        ]
        if let until = host.entry(for: definition.anchor)?.state.genesisOpenUntil {
            object[Field.genesisOpenUntil] = .string(IdentityLinkProtocolService.iso8601(until))
        } else {
            object[Field.genesisOpenUntil] = .null
        }
        return .object(object)
    }

    // MARK: Schemas

    private static var descriptorSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0["uuid"] = ExploreContract.schema(type: "string")
            $0["displayName"] = ExploreContract.schema(type: "string")
            $0["publicKey"] = ExploreContract.schema(type: "string", description: "Base64.")
            $0["algorithm"] = ExploreContract.schema(type: "string")
            $0["curveType"] = ExploreContract.schema(type: "string")
        }, requiredKeys: ["uuid", "publicKey", "algorithm", "curveType"])
    }

    private static var rowSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.anchorID] = ExploreContract.schema(type: "string")
            $0[Field.displayName] = ExploreContract.schema(type: "string")
            $0[Field.groupEndpoint] = ExploreContract.schema(type: "string")
            $0[Field.vaultEndpoint] = ExploreContract.schema(type: "string")
            $0[Field.status] = ExploreContract.schema(type: "string")
            $0[Field.refusal] = GroupEntitySchema.nullable("string")
            $0[Field.trustTier] = ExploreContract.schema(type: "string")
            $0[Field.receiptJSON] = GroupEntitySchema.nullable("data")
        })
    }

    private static var mineSchema: ValueType {
        ExploreContract.objectSchema(
            properties: [Field.groups: ExploreContract.listSchema(item: rowSchema)],
            requiredKeys: [Field.groups])
    }

    private static var policySchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.creation] = ExploreContract.schema(type: "string")
            $0[Field.maxGroupsPerCreator] = GroupEntitySchema.nullable("integer")
            $0[Field.trustTier] = ExploreContract.schema(type: "string")
            $0[Field.keyDurability] = ExploreContract.schema(type: "string")
        })
    }

    private static var headSchema: ValueType {
        ExploreContract.objectSchema(properties: [
            Field.sequence: ExploreContract.schema(type: "integer"),
            Field.headJSON: ExploreContract.schema(type: "data"),
        ])
    }

    private static var preparedSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.anchorID] = ExploreContract.schema(type: "string")
            $0[Field.definitionJSON] = ExploreContract.schema(type: "data", description: "The canonical definition file.")
            $0[Field.definitionHash] = ExploreContract.schema(type: "data")
            $0[Field.sealHash] = ExploreContract.schema(type: "data")
            $0[Field.groupEndpoint] = ExploreContract.schema(type: "string")
            $0[Field.vaultEndpoint] = ExploreContract.schema(type: "string")
        })
    }

    private static var createdSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.anchorID] = ExploreContract.schema(type: "string")
            $0[Field.sealHash] = ExploreContract.schema(type: "data")
            $0[Field.challenge] = ExploreContract.schema(type: "data")
            $0[Field.reservationExpiresAt] = ExploreContract.schema(type: "string")
            $0[Field.trustTier] = ExploreContract.schema(type: "string")
            $0[Field.summary] = ExploreContract.schema(type: "string")
        })
    }

    private static var groupResultSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.anchorID] = ExploreContract.schema(type: "string")
            $0[Field.status] = ExploreContract.schema(type: "string")
            $0[Field.refusal] = GroupEntitySchema.nullable("string")
            $0[Field.groupEndpoint] = ExploreContract.schema(type: "string")
            $0[Field.vaultEndpoint] = ExploreContract.schema(type: "string")
            $0[Field.trustTier] = ExploreContract.schema(type: "string")
            $0[Field.genesisOpenUntil] = GroupEntitySchema.nullable("string")
        })
    }

    private static var operateSchema: ValueType {
        ExploreContract.objectSchema(properties: GroupEntitySchema.object {
            $0[Field.anchorID] = ExploreContract.schema(type: "string")
            $0[Field.stopped] = ExploreContract.schema(type: "bool")
            $0[Field.recorded] = ExploreContract.schema(type: "bool")
            $0[Field.stoppedAt] = GroupEntitySchema.nullable("string")
            $0[Field.refusal] = GroupEntitySchema.nullable("string")
        })
    }

    private static var operateListSchema: ValueType {
        ExploreContract.objectSchema(
            properties: [Field.groups: ExploreContract.listSchema(item: ExploreContract.objectSchema())],
            requiredKeys: [Field.groups])
    }
}
