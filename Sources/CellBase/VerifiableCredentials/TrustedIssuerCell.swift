// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Lets one snapshot write of a cell finish before the next one starts.
private actor SnapshotWriteGate {
    private var isHeld = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func enter() async {
        guard isHeld else {
            isHeld = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    func leave() {
        if waiters.isEmpty {
            isHeld = false
        } else {
            // Hand the gate straight to the next writer.
            waiters.removeFirst().resume()
        }
    }
}

public class TrustedIssuerCell: GeneralCell {
    private static let supportedDidMethods: Set<String> = ["did:key"]
    private static let issuerAddContextKey = "trustedIssuers.issuer.addContext"
    private static let maximumEvaluationRecords = 512
    private static let maximumEvaluationIdentifierUTF8Bytes = 512
    private static let maximumEncodedEvaluationRecordBytes = 65_536
    private static let maximumCandidateCredentialBytes = 1_048_576

    private enum RuntimeBindingError: Error {
        case ownerAuthorityUnavailable
        case installationIncomplete
    }

    private struct ClaimSchema: Codable, Equatable {
        var credentialType: String?
        var subjectPath: String
        var operatorString: String
        var expectedValue: ValueType

        enum CodingKeys: String, CodingKey {
            case credentialType
            case subjectPath
            case operatorString = "operator"
            case expectedValue
        }

        func asObject() -> Object {
            var object: Object = [
                "subjectPath": .string(subjectPath),
                "operator": .string(operatorString),
                "expectedValue": expectedValue
            ]
            if let credentialType, !credentialType.isEmpty {
                object["credentialType"] = .string(credentialType)
            }
            return object
        }
    }

    private struct TrustPolicy: Codable, Equatable {
        var contextId: String
        var displayName: String
        var claimSchema: ClaimSchema?
        var threshold: Double
        var requireRevocationCheck: Bool
        var requireSubjectBinding: Bool
        var requireIndependentSources: Int
        var maxGraphDepth: Int
        var acceptedIssuerKinds: [String]
        var acceptedDidMethods: [String]
        var timeDecayHalfLifeDays: Double
        var maximumCredentialAgeSeconds: Double?
        var status: String

        func asObject() -> Object {
            var object: Object = [
                "contextId": .string(contextId),
                "displayName": .string(displayName),
                "threshold": .float(threshold),
                "requireRevocationCheck": .bool(requireRevocationCheck),
                "requireSubjectBinding": .bool(requireSubjectBinding),
                "requireIndependentSources": .integer(requireIndependentSources),
                "maxGraphDepth": .integer(maxGraphDepth),
                "acceptedIssuerKinds": .list(acceptedIssuerKinds.map { .string($0) }),
                "acceptedDidMethods": .list(acceptedDidMethods.map { .string($0) }),
                "timeDecayHalfLifeDays": .float(timeDecayHalfLifeDays),
                "status": .string(status)
            ]
            if let maximumCredentialAgeSeconds {
                object["maximumCredentialAgeSeconds"] = .float(maximumCredentialAgeSeconds)
            }
            if let claimSchema {
                object["claimSchema"] = .object(claimSchema.asObject())
            }
            return object
        }
    }

    private struct IssuerProfile: Codable, Equatable {
        var issuerId: String
        var displayName: String
        var issuerKind: String
        var baseWeight: Double
        var contexts: [String]
        var metadata: Object
        var status: String
        var updatedAt: Double

        /// Whether `other` states the same profile. `updatedAt` records when
        /// the profile last changed, so it is not part of what is stated.
        func statesSameProfile(as other: IssuerProfile) -> Bool {
            var aligned = other
            aligned.updatedAt = updatedAt
            return aligned == self
        }

        func asObject() -> Object {
            [
                "issuerId": .string(issuerId),
                "displayName": .string(displayName),
                "issuerKind": .string(issuerKind),
                "baseWeight": .float(baseWeight),
                "contexts": .list(contexts.map { .string($0) }),
                "metadata": .object(metadata),
                "status": .string(status),
                "updatedAt": .float(updatedAt)
            ]
        }
    }

    private struct TrustAttestation: Codable {
        var attestationId: String
        var subjectIssuerId: String
        var contextId: String
        var statement: String
        var weight: Double
        var scope: String
        var audience: String?
        var validFrom: String?
        var validUntil: String?
        var evidenceRef: String?
        var issuer: String
        var proof: Object?
        var status: String
        var createdAt: Double

        func asObject() -> Object {
            var object: Object = [
                "attestationId": .string(attestationId),
                "subjectIssuerId": .string(subjectIssuerId),
                "contextId": .string(contextId),
                "statement": .string(statement),
                "weight": .float(weight),
                "scope": .string(scope),
                "issuer": .string(issuer),
                "status": .string(status),
                "createdAt": .float(createdAt)
            ]
            if let audience, !audience.isEmpty {
                object["audience"] = .string(audience)
            }
            if let validFrom, !validFrom.isEmpty {
                object["validFrom"] = .string(validFrom)
            }
            if let validUntil, !validUntil.isEmpty {
                object["validUntil"] = .string(validUntil)
            }
            if let evidenceRef, !evidenceRef.isEmpty {
                object["evidenceRef"] = .string(evidenceRef)
            }
            if let proof {
                object["proof"] = .object(proof)
            }
            return object
        }
    }

    private struct EvaluationRecord: Codable {
        var evaluationId: String
        var issuerId: String
        var contextId: String
        var requesterId: String?
        var score: Double
        var decision: String
        var threshold: Double
        var reasons: [String]
        var components: Object
        var snapshotHash: String
        var createdAt: String

        func asObject() -> Object {
            var object: Object = [
                "evaluationId": .string(evaluationId),
                "issuerId": .string(issuerId),
                "contextId": .string(contextId),
                "score": .float(score),
                "decision": .string(decision),
                "threshold": .float(threshold),
                "reasons": .list(reasons.map { .string($0) }),
                "components": .object(components),
                "snapshotHash": .string(snapshotHash),
                "createdAt": .string(createdAt)
            ]
            if let requesterId, !requesterId.isEmpty {
                object["requesterId"] = .string(requesterId)
            }
            return object
        }
    }

    private struct StateSnapshot: Encodable {
        var policiesByContext: [String: TrustPolicy]
        var issuersById: [String: IssuerProfile]
        var attestationsById: [String: TrustAttestation]
        var evaluationCurrentByKey: [String: EvaluationRecord]
        var evaluationHistory: [EvaluationRecord]
    }

    private var policiesByContext: [String: TrustPolicy]
    private var issuersById: [String: IssuerProfile]
    private var attestationsById: [String: TrustAttestation]
    private var evaluationCurrentByKey: [String: EvaluationRecord]
    private var evaluationHistory: [EvaluationRecord]
    private let stateLock = NSLock()
    /// Orders this cell's snapshot writes; see `persistAcceptedMutation()`.
    private let snapshotWriteGate = SnapshotWriteGate()
    /// Coding keys that were present in the stored snapshot but could not be
    /// decoded. Non-empty means memory holds less than storage does.
    private var unreadableStoredStateKeys: [String] = []

    required init(owner: Identity) async {
        policiesByContext = [:]
        issuersById = [:]
        attestationsById = [:]
        evaluationCurrentByKey = [:]
        evaluationHistory = []
        await super.init(owner: owner)
        do {
            try await ensureRuntimeReady()
        } catch {
            CellBase.diagnosticLog(
                "TrustedIssuerCell runtime binding setup failed during initialization: \(error)",
                domain: .lifecycle
            )
        }
    }

    enum CodingKeys: CodingKey {
        case policiesByContext
        case issuersById
        case attestationsById
        case evaluationCurrentByKey
        case evaluationHistory
        case generalCell
    }

    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        var unreadableKeys: [String] = []
        policiesByContext = Self.decodeStoredState(container, .policiesByContext, default: [:], unreadable: &unreadableKeys)
        issuersById = Self.decodeStoredState(container, .issuersById, default: [:], unreadable: &unreadableKeys)
        attestationsById = Self.decodeStoredState(container, .attestationsById, default: [:], unreadable: &unreadableKeys)
        evaluationCurrentByKey = Self.decodeStoredState(container, .evaluationCurrentByKey, default: [:], unreadable: &unreadableKeys)
        evaluationHistory = Self.decodeStoredState(container, .evaluationHistory, default: [], unreadable: &unreadableKeys)
        unreadableStoredStateKeys = unreadableKeys

        try super.init(from: decoder)

        if !unreadableKeys.isEmpty {
            CellBase.diagnosticLog(
                "TrustedIssuerCell \(uuid) loaded without unreadable stored state: \(unreadableKeys.joined(separator: ", "))",
                domain: .lifecycle
            )
        }

        evaluationHistory = Self.boundedEvaluationHistory(evaluationHistory)
        evaluationCurrentByKey = Self.boundedCurrentEvaluations(
            evaluationCurrentByKey.values,
            policiesByContext: policiesByContext,
            issuersById: issuersById
        )
    }

    /// Decoding stays lenient (a missing or unreadable part starts empty), but
    /// a part that was stored and could not be read is remembered so the
    /// write-through persist does not replace it with the empty value.
    private static func decodeStoredState<Value: Decodable>(
        _ container: KeyedDecodingContainer<CodingKeys>,
        _ key: CodingKeys,
        default defaultValue: Value,
        unreadable: inout [String]
    ) -> Value {
        guard container.contains(key) else {
            return defaultValue
        }
        do {
            return try container.decode(Value.self, forKey: key)
        } catch {
            unreadable.append(key.stringValue)
            return defaultValue
        }
    }

    public override func encode(to encoder: Encoder) throws {
        let state = stateSnapshot()
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(state.policiesByContext, forKey: .policiesByContext)
        try container.encode(state.issuersById, forKey: .issuersById)
        try container.encode(state.attestationsById, forKey: .attestationsById)
        try container.encode(state.evaluationCurrentByKey, forKey: .evaluationCurrentByKey)
        try container.encode(state.evaluationHistory, forKey: .evaluationHistory)
        try super.encode(to: encoder)
    }

    public override func installCellRuntimeBindingsForAccess() async throws {
        let owner = try await runtimeBindingOwner()
        await setupPermissions(owner: owner)
        await setupKeys(owner: owner)
        let requiredKeys = Set([
            "trustedIssuers.state",
            "trustedIssuers.evaluate",
            "trustedIssuers.evaluateSigned",
            "trustedIssuers.policy.upsert"
        ])
        guard requiredKeys.isSubset(of: Set(schemaDict.keys)) else {
            throw RuntimeBindingError.installationIncomplete
        }
    }

    private func runtimeBindingOwner() async throws -> Identity {
        if owner.identityVault != nil,
           await verifyRequesterIdentityControl(owner) {
            return owner
        }
        guard let vault = CellBase.defaultIdentityVault,
              let restoredOwner = await vault.identity(forUUID: owner.uuid),
              restoredOwner.referencesSameSigningIdentity(as: owner),
              await verifyRequesterIdentityControl(restoredOwner) else {
            throw RuntimeBindingError.ownerAuthorityUnavailable
        }
        return restoredOwner
    }

    private func setupPermissions(owner: Identity) async {
        let requiredGrant = Grant(keypath: "trustedIssuers", permission: "rw--")
        if agreementTemplate.checkGrant(requestedGrant: requiredGrant) == false {
            agreementTemplate.addGrant(requiredGrant)
        }
    }

    /// Trust evaluation is a proof-verification service, not a policy-writing
    /// capability. During Agreement condition evaluation the normal contract
    /// lookup is intentionally disabled to prevent recursive authorization.
    /// Permit only a requester that proves control of its signing key to pass
    /// GeneralCell's root dispatch and the exact evaluation intercept. Every
    /// policy, issuer, and attestation mutation still requires owner/Contract
    /// authority through the normal authorization path.
    public override func validateCellSpecificAccess(
        _ requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> Bool {
        guard requestedAccess == "-w--",
              keypath == "trustedIssuers"
                || keypath == "trustedIssuers.evaluate"
                || keypath == "trustedIssuers.evaluateSigned" else {
            return false
        }
        return await verifyRequesterIdentityControl(identity)
    }

    private func setupKeys(owner: Identity) async {
        // TrustedIssuer participates in Agreement admission. Under strict
        // Explore enforcement every contract must exist before its handler is
        // installed or proof evaluation can be advertised but not dispatchable.
        await registerContracts(requester: owner)

        await addInterceptForGet(requester: owner, key: "trustedIssuers.state") { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("r---", at: "trustedIssuers.state", for: requester) else {
                return .string("denied")
            }
            return await self.stateValue(requester: requester)
        }
        await addInterceptForGet(requester: owner, key: "trustedIssuers.policies") { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("r---", at: "trustedIssuers.policies", for: requester) else {
                return .string("denied")
            }
            let policies = self.stateSnapshot().policiesByContext
            return .list(policies.values.sorted(by: { $0.contextId < $1.contextId }).map { .object($0.asObject()) })
        }
        await addInterceptForGet(requester: owner, key: "trustedIssuers.issuers") { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("r---", at: "trustedIssuers.issuers", for: requester) else {
                return .string("denied")
            }
            let issuers = self.stateSnapshot().issuersById
            return .list(issuers.values.sorted(by: { $0.issuerId < $1.issuerId }).map { .object($0.asObject()) })
        }
        await addInterceptForGet(requester: owner, key: "trustedIssuers.attestations") { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("r---", at: "trustedIssuers.attestations", for: requester) else {
                return .string("denied")
            }
            let attestations = self.stateSnapshot().attestationsById
            return .list(attestations.values.sorted(by: { $0.attestationId < $1.attestationId }).map { .object($0.asObject()) })
        }
        await addInterceptForGet(requester: owner, key: "trustedIssuers.evaluations.current") { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("r---", at: "trustedIssuers.evaluations.current", for: requester) else {
                return .string("denied")
            }
            let evaluations = self.stateSnapshot().evaluationCurrentByKey
            return .list(evaluations.values.sorted(by: { $0.evaluationId < $1.evaluationId }).map { .object($0.asObject()) })
        }
        await addInterceptForGet(requester: owner, key: "trustedIssuers.evaluations.history") { [weak self] _, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("r---", at: "trustedIssuers.evaluations.history", for: requester) else {
                return .string("denied")
            }
            return .list(self.stateSnapshot().evaluationHistory.map { .object($0.asObject()) })
        }

        await addInterceptForSet(requester: owner, key: "trustedIssuers.policy.upsert") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.policy.upsert", for: requester) else {
                return .string("denied")
            }
            return try await self.handlePolicyUpsert(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: "trustedIssuers.policy.delete") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.policy.delete", for: requester) else {
                return .string("denied")
            }
            return try await self.handlePolicyDelete(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: "trustedIssuers.issuer.upsert") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.issuer.upsert", for: requester) else {
                return .string("denied")
            }
            return try await self.handleIssuerUpsert(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: Self.issuerAddContextKey) { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: Self.issuerAddContextKey, for: requester),
                  self.requesterIsCellOwner(requester) else {
                return .string("denied")
            }
            return try await self.handleIssuerAddContext(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: "trustedIssuers.issuer.delete") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.issuer.delete", for: requester) else {
                return .string("denied")
            }
            return try await self.handleIssuerDelete(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: "trustedIssuers.attestation.publish") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.attestation.publish", for: requester) else {
                return .string("denied")
            }
            return try await self.handleAttestationPublish(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: "trustedIssuers.attestation.revoke") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.attestation.revoke", for: requester) else {
                return .string("denied")
            }
            return try await self.handleAttestationRevoke(payload: value, requester: requester)
        }
        await addInterceptForSet(requester: owner, key: "trustedIssuers.evaluate") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.evaluate", for: requester) else {
                return .string("denied")
            }
            return try await self.handleEvaluate(payload: value, requester: requester)
        }

        await addInterceptForSet(requester: owner, key: "trustedIssuers.evaluateSigned") { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "trustedIssuers.evaluateSigned", for: requester) else {
                return .string("denied")
            }
            guard case let .object(requestObject) = value,
                  let contextID = self.stringValue(requestObject["contextId"]),
                  case let .object(candidateCredential)? = requestObject["candidateVc"],
                  case let .object(agreementCondition)? = requestObject["agreementCondition"],
                  self.stringValue(agreementCondition["kind"]) == "prove",
                  self.stringValue(agreementCondition["title"]) == contextID else {
                return .string("error: evaluateSigned requires candidateVc and the exact prove agreementCondition bound to contextId")
            }
            let state = self.stateSnapshot()
            guard let policy = state.policiesByContext[contextID], policy.status == "active" else {
                return .string("error: no active policy for contextId")
            }
            if let schema = policy.claimSchema {
                let suppliedCredentialType = self.stringValue(agreementCondition["requiredCredentialType"]) ?? ""
                let suppliedClaimPath = self.stringValue(agreementCondition["subjectClaimPath"]) ?? ""
                guard suppliedCredentialType == (schema.credentialType ?? ""),
                      suppliedClaimPath == schema.subjectPath else {
                    return .string("error: agreementCondition does not match the active policy claim schema")
                }
            }
            let evaluation = try await self.handleEvaluate(payload: value, requester: requester)
            guard case let .object(evaluationObject) = evaluation else {
                return evaluation
            }
            let verifier = try await self.runtimeBindingOwner()
            let evidenceBinding = try TrustedIssuerEvaluationReceipt.evidenceBinding(
                candidateCredential: candidateCredential,
                policySnapshot: policy.asObject(),
                agreementCondition: agreementCondition,
                evaluation: evaluationObject
            )
            let receipt = try await TrustedIssuerEvaluationReceipt.issue(
                evaluation: evaluationObject,
                verifier: verifier,
                evidenceBinding: evidenceBinding
            )
            return .object(receipt.asObject())
        }

    }

    private func stateValue(requester: Identity) async -> ValueType {
        let state = stateSnapshot()
        let policyList = state.policiesByContext.values
            .sorted(by: { $0.contextId < $1.contextId })
            .map { ValueType.object($0.asObject()) }
        let issuerList = state.issuersById.values
            .sorted(by: { $0.issuerId < $1.issuerId })
            .map { ValueType.object($0.asObject()) }
        let attestationList = state.attestationsById.values
            .sorted(by: { $0.attestationId < $1.attestationId })
            .map { ValueType.object($0.asObject()) }
        let currentEvaluations = state.evaluationCurrentByKey.values
            .sorted(by: { $0.evaluationId < $1.evaluationId })
            .map { ValueType.object($0.asObject()) }

        return .object([
            "policyCount": .integer(policyList.count),
            "issuerCount": .integer(issuerList.count),
            "attestationCount": .integer(attestationList.count),
            "evaluationCurrentCount": .integer(currentEvaluations.count),
            "evaluationHistoryCount": .integer(state.evaluationHistory.count),
            "supportedDidMethods": .list(Self.supportedDidMethods.sorted().map { .string($0) }),
            "policies": .list(policyList),
            "issuers": .list(issuerList),
            "attestations": .list(attestationList),
            "evaluationsCurrent": .list(currentEvaluations)
        ])
    }

    private func handlePolicyUpsert(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.policy.upsert")
        }
        guard let contextId = stringValue(object["contextId"]), !contextId.isEmpty else {
            return .string("error: missing contextId")
        }
        guard Self.evaluationIdentifierIsBounded(contextId) else {
            return .string(Self.identifierLimitError)
        }

        let claimSchema: ClaimSchema?
        if case .object(let claimObject)? = object["claimSchema"] {
            guard let subjectPath = stringValue(claimObject["subjectPath"]), !subjectPath.isEmpty else {
                return .string("error: missing claimSchema.subjectPath")
            }
            let op = stringValue(claimObject["operator"]) ?? ">="
            guard let expectedValue = claimObject["expectedValue"] else {
                return .string("error: missing claimSchema.expectedValue")
            }
            claimSchema = ClaimSchema(
                credentialType: stringValue(claimObject["credentialType"]),
                subjectPath: subjectPath,
                operatorString: op,
                expectedValue: expectedValue
            )
        } else {
            claimSchema = nil
        }

        guard let maximumCredentialAgeSeconds = doubleValue(object["maximumCredentialAgeSeconds"]),
              maximumCredentialAgeSeconds.isFinite,
              maximumCredentialAgeSeconds > 0 else {
            return .string("error: missing or invalid maximumCredentialAgeSeconds")
        }
        let acceptedDidMethods = stringList(object["acceptedDidMethods"])
        let unsupportedDidMethods = acceptedDidMethods.filter { Self.supportedDidMethods.contains($0) == false }
        guard unsupportedDidMethods.isEmpty else {
            return .string("error: unsupported acceptedDidMethods: \(unsupportedDidMethods.sorted().joined(separator: ","))")
        }
        let requireIndependentSources: Int
        if let rawIndependentSources = object["requireIndependentSources"] {
            guard let parsed = intValue(rawIndependentSources), parsed >= 0 else {
                return .string("error: requireIndependentSources must be a non-negative integer")
            }
            requireIndependentSources = parsed
        } else {
            requireIndependentSources = 1
        }
        let maxGraphDepth: Int
        if let rawGraphDepth = object["maxGraphDepth"] {
            guard let parsed = intValue(rawGraphDepth), parsed >= 0 else {
                return .string("error: maxGraphDepth must be a non-negative integer")
            }
            maxGraphDepth = parsed
        } else {
            maxGraphDepth = 2
        }
        let policy = TrustPolicy(
            contextId: contextId,
            displayName: stringValue(object["displayName"]) ?? contextId,
            claimSchema: claimSchema,
            threshold: clamp(doubleValue(object["threshold"]) ?? 0.7),
            requireRevocationCheck: boolValue(object["requireRevocationCheck"], default: false),
            requireSubjectBinding: boolValue(object["requireSubjectBinding"], default: true),
            requireIndependentSources: requireIndependentSources,
            maxGraphDepth: maxGraphDepth,
            acceptedIssuerKinds: stringList(object["acceptedIssuerKinds"]),
            acceptedDidMethods: acceptedDidMethods,
            timeDecayHalfLifeDays: max(1.0, doubleValue(object["timeDecayHalfLifeDays"]) ?? 180.0),
            maximumCredentialAgeSeconds: maximumCredentialAgeSeconds,
            status: stringValue(object["status"]) ?? "active"
        )
        let changed = withStateLock { () -> Bool in
            // Restating the stored policy changes nothing, so it keeps the
            // cached evaluations and does not rewrite the stored snapshot.
            if policiesByContext[contextId] == policy {
                return false
            }
            policiesByContext[contextId] = policy
            evaluationCurrentByKey = evaluationCurrentByKey.filter {
                $0.value.contextId != contextId
            }
            return true
        }
        await persistAcceptedMutation(changedState: changed)
        return .object(policy.asObject())
    }

    private func handlePolicyDelete(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.policy.delete")
        }
        guard let contextId = stringValue(object["contextId"]), !contextId.isEmpty else {
            return .string("error: missing contextId")
        }
        guard Self.evaluationIdentifierIsBounded(contextId) else {
            return .string(Self.identifierLimitError)
        }
        let removed = withStateLock {
            let removed = policiesByContext.removeValue(forKey: contextId) != nil
            evaluationCurrentByKey = evaluationCurrentByKey.filter {
                $0.value.contextId != contextId
            }
            return removed
        }
        // A delete that removed nothing still checks storage: a repeated
        // delete is how a caller repairs a snapshot write that failed the
        // first time.
        await persistAcceptedMutation(changedState: removed)
        return .object(["contextId": .string(contextId), "removed": .bool(removed)])
    }

    private func handleIssuerUpsert(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.issuer.upsert")
        }
        guard let issuerId = stringValue(object["issuerId"]), !issuerId.isEmpty else {
            return .string("error: missing issuerId")
        }
        guard Self.evaluationIdentifierIsBounded(issuerId) else {
            return .string(Self.identifierLimitError)
        }
        let status = stringValue(object["status"]) ?? "active"
        guard case let .list(contextValues)? = object["contexts"] else {
            if status == "active" {
                return .string("error: an active issuer must declare at least one allowed context")
            }
            return .string("error: issuer contexts must be supplied as a list")
        }
        let contexts = contextValues.compactMap { value -> String? in
            guard case let .string(context) = value else { return nil }
            return context
        }
        guard contexts.count == contextValues.count,
              contexts.allSatisfy({ !$0.isEmpty && Self.evaluationIdentifierIsBounded($0) }) else {
            return .string("error: issuer contexts must be non-empty and each fit the identifier limit")
        }
        let normalizedContexts = Array(Set(contexts)).sorted()
        guard status != "active" || !normalizedContexts.isEmpty else {
            return .string("error: an active issuer must declare at least one allowed context")
        }
        let profile = IssuerProfile(
            issuerId: issuerId,
            displayName: stringValue(object["displayName"]) ?? issuerId,
            issuerKind: stringValue(object["issuerKind"]) ?? "person",
            baseWeight: clamp(doubleValue(object["baseWeight"]) ?? 0.5),
            contexts: normalizedContexts,
            metadata: objectValue(object["metadata"]) ?? [:],
            status: status,
            updatedAt: Date().timeIntervalSince1970
        )
        let (stored, changed) = withStateLock { () -> (IssuerProfile, Bool) in
            // Restating the stored profile changes nothing: it keeps its
            // `updatedAt`, the cached evaluations stay, and the stored
            // snapshot is not rewritten. A host that seeds its issuers on
            // every start relies on this.
            if let existing = issuersById[issuerId], existing.statesSameProfile(as: profile) {
                return (existing, false)
            }
            issuersById[issuerId] = profile
            // Issuers may be recursive attestation sources for any candidate.
            // Clear the cache rather than leaving downstream trust snapshots stale.
            evaluationCurrentByKey.removeAll(keepingCapacity: true)
            return (profile, true)
        }
        await persistAcceptedMutation(changedState: changed)
        return .object(stored.asObject())
    }

    /// Adds one allowed context to an existing issuer profile and leaves every
    /// other field as it was. `issuer.upsert` replaces the whole profile, so two
    /// consumers that each list the same issuer would otherwise overwrite each
    /// other's context. Unknown issuers are refused: a profile is created only
    /// by `issuer.upsert`, where weight, kind and status are stated explicitly.
    private func handleIssuerAddContext(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for \(Self.issuerAddContextKey)")
        }
        guard let issuerId = stringValue(object["issuerId"]), !issuerId.isEmpty else {
            return .string("error: missing issuerId")
        }
        guard let contextId = stringValue(object["contextId"]), !contextId.isEmpty else {
            return .string("error: missing contextId")
        }
        guard Self.evaluationIdentifierIsBounded(issuerId),
              Self.evaluationIdentifierIsBounded(contextId) else {
            return .string(Self.identifierLimitError)
        }
        guard let merged = withStateLock({ () -> (profile: IssuerProfile, changed: Bool)? in
            guard var profile = issuersById[issuerId] else {
                return nil
            }
            // A context that is already listed changes nothing.
            if profile.contexts.contains(contextId) {
                return (profile, false)
            }
            // Read, merge and write under one lock so concurrent additions
            // cannot lose each other's context.
            profile.contexts = Array(Set(profile.contexts).union([contextId])).sorted()
            profile.updatedAt = Date().timeIntervalSince1970
            issuersById[issuerId] = profile
            evaluationCurrentByKey.removeAll(keepingCapacity: true)
            return (profile, true)
        }) else {
            return .string("error: issuer not found")
        }
        await persistAcceptedMutation(changedState: merged.changed)
        return .object(merged.profile.asObject())
    }

    private func handleIssuerDelete(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.issuer.delete")
        }
        guard let issuerId = stringValue(object["issuerId"]), !issuerId.isEmpty else {
            return .string("error: missing issuerId")
        }
        guard Self.evaluationIdentifierIsBounded(issuerId) else {
            return .string(Self.identifierLimitError)
        }
        let removed = withStateLock {
            let removed = issuersById.removeValue(forKey: issuerId) != nil
            evaluationCurrentByKey.removeAll(keepingCapacity: true)
            return removed
        }
        // A delete that removed nothing still checks storage: a repeated
        // delete is how a caller repairs a snapshot write that failed the
        // first time.
        await persistAcceptedMutation(changedState: removed)
        return .object(["issuerId": .string(issuerId), "removed": .bool(removed)])
    }

    private func handleAttestationPublish(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.attestation.publish")
        }
        guard let subjectIssuerId = stringValue(object["subjectIssuerId"]), !subjectIssuerId.isEmpty else {
            return .string("error: missing subjectIssuerId")
        }
        guard let contextId = stringValue(object["contextId"]), !contextId.isEmpty else {
            return .string("error: missing contextId")
        }
        let attestationId = stringValue(object["attestationId"]) ?? UUID().uuidString
        let attestationIssuer = stringValue(object["issuer"]) ?? requester.uuid
        guard [subjectIssuerId, contextId, attestationId, attestationIssuer]
            .allSatisfy(Self.evaluationIdentifierIsBounded) else {
            return .string(Self.identifierLimitError)
        }
        let attestation = TrustAttestation(
            attestationId: attestationId,
            subjectIssuerId: subjectIssuerId,
            contextId: contextId,
            statement: stringValue(object["statement"]) ?? "trusted_for_context",
            weight: clamp(doubleValue(object["weight"]) ?? 0.3),
            scope: stringValue(object["scope"]) ?? "private",
            audience: stringValue(object["audience"]),
            validFrom: stringValue(object["validFrom"]),
            validUntil: stringValue(object["validUntil"]),
            evidenceRef: stringValue(object["evidenceRef"]),
            issuer: attestationIssuer,
            proof: objectValue(object["proof"]),
            status: "active",
            createdAt: Date().timeIntervalSince1970
        )
        withStateLock {
            attestationsById[attestationId] = attestation
            evaluationCurrentByKey = evaluationCurrentByKey.filter {
                $0.value.contextId != contextId
            }
        }
        await persistAcceptedMutation()
        return .object(attestation.asObject())
    }

    private func handleAttestationRevoke(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.attestation.revoke")
        }
        guard let attestationId = stringValue(object["attestationId"]), !attestationId.isEmpty else {
            return .string("error: missing attestationId")
        }
        guard Self.evaluationIdentifierIsBounded(attestationId) else {
            return .string(Self.identifierLimitError)
        }
        guard let attestation = withStateLock({ () -> TrustAttestation? in
            guard var attestation = attestationsById[attestationId] else {
                return nil
            }
            attestation.status = "revoked"
            attestationsById[attestationId] = attestation
            evaluationCurrentByKey = evaluationCurrentByKey.filter {
                $0.value.contextId != attestation.contextId
            }
            return attestation
        }) else {
            return .string("error: attestation not found")
        }
        await persistAcceptedMutation()
        return .object(attestation.asObject())
    }

    private func handleEvaluate(payload: ValueType, requester: Identity) async throws -> ValueType {
        guard case .object(let object) = payload else {
            return .string("error: invalid payload for trustedIssuers.evaluate")
        }
        guard let contextId = stringValue(object["contextId"]), !contextId.isEmpty else {
            return .string("error: missing contextId")
        }
        guard let issuerId = stringValue(object["issuerId"]), !issuerId.isEmpty else {
            return .string("error: missing issuerId")
        }
        let evaluationId = stringValue(object["evaluationId"]) ?? UUID().uuidString
        guard Self.evaluationIdentifierIsBounded(contextId),
              Self.evaluationIdentifierIsBounded(issuerId),
              Self.evaluationIdentifierIsBounded(evaluationId) else {
            return .string(
                "error: contextId, issuerId, and evaluationId must each be at most \(Self.maximumEvaluationIdentifierUTF8Bytes) UTF-8 bytes"
            )
        }
        let state = stateSnapshot()
        guard let policy = state.policiesByContext[contextId], policy.status == "active" else {
            return .string("error: no active policy for contextId")
        }

        guard let requesterId = try? requester.did() else {
            return .string("error: requester has no verifiable DID")
        }
        if let suppliedRequesterId = stringValue(object["requesterId"]),
           suppliedRequesterId != requesterId {
            return .string("error: requesterId does not match authenticated requester")
        }
        let nowDate = Date()
        let nowIso = iso8601(nowDate)
        var reasons = [String]()
        var components: Object = [
            "baseWeight": .float(0),
            "endorsementContribution": .float(0),
            "freshnessFactor": .float(1),
            "diversityFactor": .float(1),
            "penalties": .float(0)
        ]

        guard let issuerProfile = state.issuersById[issuerId], issuerProfile.status == "active" else {
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: ["issuer_not_registered_or_inactive"],
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record, updateCurrent: false)
            return .object(record.asObject())
        }

        guard issuerProfile.contexts.contains(contextId) else {
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: ["issuer_context_not_allowed"],
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record, updateCurrent: false)
            return .object(record.asObject())
        }

        if !policy.acceptedIssuerKinds.isEmpty && !policy.acceptedIssuerKinds.contains(issuerProfile.issuerKind) {
            reasons.append("issuer_kind_not_allowed")
        }
        if let issuerDidMethod = Self.didMethod(of: issuerId) {
            if Self.supportedDidMethods.contains(issuerDidMethod) == false {
                reasons.append("issuer_did_method_unsupported")
            } else if !policy.acceptedDidMethods.isEmpty && !policy.acceptedDidMethods.contains(issuerDidMethod) {
                reasons.append("issuer_did_method_not_allowed")
            }
        } else {
            reasons.append("issuer_did_method_invalid")
        }

        if !reasons.isEmpty {
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: reasons.sorted(),
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record)
            return .object(record.asObject())
        }

        guard let vcObject = objectValue(object["candidateVc"]) else {
            reasons.append("missing_candidate_vc")
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: reasons.sorted(),
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record)
            return .object(record.asObject())
        }
        guard let encodedCandidate = try? JSONEncoder().encode(vcObject),
              encodedCandidate.count <= Self.maximumCandidateCredentialBytes else {
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: ["candidate_vc_too_large"],
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record)
            return .object(record.asObject())
        }

        let vcValidation = try await validateCredential(
            vcObject: vcObject,
            expectedIssuerId: issuerId,
            policy: policy,
            requesterId: requesterId
        )
        reasons.append(contentsOf: vcValidation.reasons)
        if !vcValidation.isValid {
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: reasons.sorted(),
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record)
            return .object(record.asObject())
        }

        let liveAttestations = state.attestationsById.values
            .filter { $0.subjectIssuerId == issuerId && $0.contextId == contextId && $0.status == "active" }
            .filter { attestationIsTimeValid($0, now: nowDate) }
            .filter { attestation in
                guard let sourceIssuer = state.issuersById[attestation.issuer] else {
                    return false
                }
                return Self.issuerAllowsTrust(
                    sourceIssuer,
                    in: contextId,
                    under: policy
                )
            }
            .sorted(by: { lhs, rhs in
                if lhs.issuer == rhs.issuer {
                    return lhs.attestationId < rhs.attestationId
                }
                return lhs.issuer < rhs.issuer
            })

        let uniqueSourceCount = Set(liveAttestations.map { $0.issuer }).count
        if uniqueSourceCount < policy.requireIndependentSources {
            reasons.append("insufficient_independent_sources")
            let record = finalizeRecord(
                evaluationId: evaluationId,
                issuerId: issuerId,
                contextId: contextId,
                requesterId: requesterId,
                score: 0.0,
                threshold: policy.threshold,
                decision: "untrusted",
                reasons: reasons.sorted(),
                components: components,
                createdAt: nowIso
            )
            storeEvaluation(record: record)
            return .object(record.asObject())
        }

        let baseWeight = clamp(issuerProfile.baseWeight)
        let halfLife = max(1.0, policy.timeDecayHalfLifeDays)
        var endorsementSum = 0.0
        var freshnessSamples = [Double]()
        for attestation in liveAttestations {
            let sourceTrust = sourceTrust(
                issuerId: attestation.issuer,
                contextId: contextId,
                maxDepth: policy.maxGraphDepth,
                visited: Set([issuerId]),
                state: state,
                now: nowDate
            )
            let freshness = freshnessFactor(attestation: attestation, now: nowDate, halfLifeDays: halfLife)
            freshnessSamples.append(freshness)
            endorsementSum += clamp(attestation.weight) * sourceTrust * freshness
        }
        let normalizedEndorsement = 1.0 - Foundation.exp(-endorsementSum)
        let diversityFactor: Double
        if policy.requireIndependentSources <= 1 {
            diversityFactor = 1.0
        } else {
            diversityFactor = clamp(Double(uniqueSourceCount) / Double(policy.requireIndependentSources), min: 0.7, max: 1.0)
        }
        let penalties = 0.0
        let rawScore = (0.6 * baseWeight) + (0.4 * normalizedEndorsement)
        let score = clamp((rawScore * diversityFactor) - penalties)
        let decision = score >= policy.threshold ? "trusted" : "untrusted"
        reasons.append(decision == "trusted" ? "trust_threshold_met" : "trust_threshold_not_met")

        components["baseWeight"] = .float(baseWeight)
        components["endorsementContribution"] = .float(normalizedEndorsement)
        components["freshnessFactor"] = .float(freshnessSamples.isEmpty ? 1.0 : (freshnessSamples.reduce(0.0, +) / Double(freshnessSamples.count)))
        components["diversityFactor"] = .float(diversityFactor)
        components["penalties"] = .float(penalties)

        let record = finalizeRecord(
            evaluationId: evaluationId,
            issuerId: issuerId,
            contextId: contextId,
            requesterId: requesterId,
            score: score,
            threshold: policy.threshold,
            decision: decision,
            reasons: reasons.sorted(),
            components: components,
            createdAt: nowIso
        )
        storeEvaluation(record: record)
        return .object(record.asObject())
    }

    private func validateCredential(
        vcObject: Object,
        expectedIssuerId: String,
        policy: TrustPolicy,
        requesterId: String?
    ) async throws -> (isValid: Bool, reasons: [String]) {
        var reasons = [String]()

        if !hasVCContext(vcObject) {
            reasons.append("vc_context_missing")
        }
        if !hasType(vcObject["type"], required: "VerifiableCredential") {
            reasons.append("vc_type_missing")
        }
        guard let vcIssuer = issuerIdFromVC(vcObject) else {
            reasons.append("vc_issuer_missing")
            return (false, reasons)
        }
        if vcIssuer != expectedIssuerId {
            reasons.append("vc_issuer_mismatch")
        }
        if vcObject["credentialSubject"] == nil {
            reasons.append("vc_credential_subject_missing")
        }

        if !credentialTimeWindowValid(
            vcObject,
            maximumCredentialAgeSeconds: policy.maximumCredentialAgeSeconds
        ) {
            reasons.append("vc_time_window_invalid")
        }

        // purpose://candidate.informasjonssystemer-gruppeentitet.condition:
        // a validUntil inside credentialSubject is covered by the proof, so it
        // is enforced; an unreadable one fails closed.
        if let subjectValidity = subjectValidUntil(vcObject) {
            if let until = subjectValidity, until >= Date() {
                reasons.append("vc_subject_validity_ok")
            } else {
                reasons.append("vc_subject_validity_expired")
            }
        }

        if policy.requireRevocationCheck {
            // Embedded status is issuer-authored metadata, not a live status
            // resolver. Only an issuer whose signed status list the node
            // mirrors (CredentialStatusRegistry) can pass; the check is local.
            let registry = CredentialStatusRegistry.shared
            if await registry.hasMirror(issuerDID: vcIssuer), case .string(let credentialID)? = vcObject["id"] {
                switch await registry.status(issuerDID: vcIssuer, credentialID: credentialID) {
                case .valid: reasons.append("revocation_status_valid")
                case .revoked: reasons.append("revocation_check_failed")
                case .unknown: reasons.append("revocation_status_unknown")
                }
            } else {
                reasons.append("revocation_check_unsupported")
            }
        }

        if let schema = policy.claimSchema {
            if let credentialType = schema.credentialType, !credentialType.isEmpty, !hasType(vcObject["type"], required: credentialType) {
                reasons.append("credential_type_not_allowed")
            }
            guard let leftValue = try? vcObject.get(keypath: schema.subjectPath) else {
                reasons.append("claim_subject_path_missing")
                return (false, reasons)
            }
            if !compareValues(left: leftValue, op: schema.operatorString, right: schema.expectedValue) {
                reasons.append("claim_predicate_not_met")
            }
        }

        if policy.requireSubjectBinding {
            let subjectId = subjectIdFromVC(vcObject)
            if subjectId == nil {
                reasons.append("subject_binding_missing")
            } else if let requesterId, subjectId != requesterId {
                reasons.append("subject_binding_mismatch")
            }
        }

        do {
            let verified = try await cryptographicallyVerify(vcObject: vcObject)
            if verified {
                reasons.append("vc_signature_valid")
            } else {
                reasons.append("vc_signature_invalid")
            }
        } catch {
            reasons.append("vc_crypto_verification_error")
        }

        let hardFailures: Set<String> = [
            "vc_context_missing",
            "vc_type_missing",
            "vc_issuer_missing",
            "vc_issuer_mismatch",
            "vc_credential_subject_missing",
            "vc_time_window_invalid",
            "revocation_check_failed",
            "revocation_check_unsupported",
            "revocation_status_unknown",
            "vc_subject_validity_expired",
            "claim_subject_path_missing",
            "claim_predicate_not_met",
            "subject_binding_missing",
            "subject_binding_mismatch",
            "vc_signature_invalid",
            "vc_crypto_verification_error",
            "credential_type_not_allowed",
            "issuer_did_method_unsupported",
            "issuer_did_method_invalid",
            "issuer_did_method_not_allowed"
        ]
        let failed = reasons.contains(where: { hardFailures.contains($0) })
        return (!failed, reasons)
    }

    private func cryptographicallyVerify(vcObject: Object) async throws -> Bool {
        guard vcObject["id"] != nil,
              vcObject["issuanceDate"] != nil else {
            return false
        }
        let claimData = try JSONEncoder().encode(vcObject)
        let claim = try JSONDecoder().decode(VCClaim.self, from: claimData)
        return try await claim.verify()
    }

    private func storeEvaluation(record: EvaluationRecord, updateCurrent: Bool = true) {
        withStateLock {
            if updateCurrent {
                let key = Self.currentEvaluationKey(for: record)
                evaluationCurrentByKey[key] = record
                if evaluationCurrentByKey.count > Self.maximumEvaluationRecords,
                   let oldestKey = evaluationCurrentByKey.min(by: { lhs, rhs in
                       if Self.evaluationRecordPrecedes(lhs.value, rhs.value) {
                           return true
                       }
                       if Self.evaluationRecordPrecedes(rhs.value, lhs.value) {
                           return false
                       }
                       return lhs.key < rhs.key
                   })?.key {
                    evaluationCurrentByKey.removeValue(forKey: oldestKey)
                }
            }
            evaluationHistory.append(record)
            if evaluationHistory.count > Self.maximumEvaluationRecords {
                evaluationHistory.removeFirst(
                    evaluationHistory.count - Self.maximumEvaluationRecords
                )
            }
        }
    }

    private static func evaluationIdentifierIsBounded(_ value: String) -> Bool {
        value.utf8.count <= maximumEvaluationIdentifierUTF8Bytes
    }

    private static var identifierLimitError: String {
        "error: identifiers must each be at most \(maximumEvaluationIdentifierUTF8Bytes) UTF-8 bytes"
    }

    private static func currentEvaluationKey(for record: EvaluationRecord) -> String {
        "\(record.contextId.utf8.count):\(record.contextId)\(record.issuerId)"
    }

    private static func issuerAllowsTrust(
        _ issuer: IssuerProfile,
        in contextId: String,
        under policy: TrustPolicy? = nil
    ) -> Bool {
        guard issuer.status == "active", issuer.contexts.contains(contextId) else {
            return false
        }
        guard let policy else { return true }
        if !policy.acceptedIssuerKinds.isEmpty,
           !policy.acceptedIssuerKinds.contains(issuer.issuerKind) {
            return false
        }
        guard let method = didMethod(of: issuer.issuerId),
              supportedDidMethods.contains(method) else {
            return false
        }
        return policy.acceptedDidMethods.isEmpty || policy.acceptedDidMethods.contains(method)
    }

    private static func boundedEvaluationHistory(
        _ records: [EvaluationRecord]
    ) -> [EvaluationRecord] {
        Array(
            records
                .filter(Self.evaluationRecordIsBounded)
                .suffix(maximumEvaluationRecords)
        )
    }

    private static func boundedCurrentEvaluations<S: Sequence>(
        _ records: S,
        policiesByContext: [String: TrustPolicy],
        issuersById: [String: IssuerProfile]
    ) -> [String: EvaluationRecord] where S.Element == EvaluationRecord {
        var newestByKey = [String: EvaluationRecord]()
        for record in records where evaluationRecordIsBounded(record) {
            guard let policy = policiesByContext[record.contextId], policy.status == "active",
                  let issuer = issuersById[record.issuerId],
                  issuerAllowsTrust(issuer, in: record.contextId) else {
                continue
            }
            let key = currentEvaluationKey(for: record)
            if let existing = newestByKey[key],
               evaluationRecordPrecedes(record, existing) {
                continue
            }
            newestByKey[key] = record
        }

        if newestByKey.count > maximumEvaluationRecords {
            let keysToRemove = newestByKey
                .sorted { lhs, rhs in
                    if evaluationRecordPrecedes(lhs.value, rhs.value) {
                        return true
                    }
                    if evaluationRecordPrecedes(rhs.value, lhs.value) {
                        return false
                    }
                    return lhs.key < rhs.key
                }
                .prefix(newestByKey.count - maximumEvaluationRecords)
                .map(\.key)
            for key in keysToRemove {
                newestByKey.removeValue(forKey: key)
            }
        }
        return newestByKey
    }

    private static func evaluationRecordIdentifiersAreBounded(
        _ record: EvaluationRecord
    ) -> Bool {
        evaluationIdentifierIsBounded(record.evaluationId)
            && evaluationIdentifierIsBounded(record.contextId)
            && evaluationIdentifierIsBounded(record.issuerId)
    }

    private static func evaluationRecordIsBounded(_ record: EvaluationRecord) -> Bool {
        evaluationRecordIdentifiersAreBounded(record)
            && canonicalEvaluationData(record).count <= maximumEncodedEvaluationRecordBytes
            && evaluationRecordHashIsValid(record)
    }

    private static func evaluationRecordHashIsValid(_ record: EvaluationRecord) -> Bool {
        guard let canonicalData = canonicalSnapshotData(for: record) else { return false }
        let hash = record.snapshotHash
        let isLowercaseSHA256 = hash.utf8.count == 64
            && hash.utf8.allSatisfy { byte in
                (48...57).contains(byte) || (97...102).contains(byte)
            }
        if isLowercaseSHA256 {
            return hash == FlowHasher.sha256Hex(canonicalData)
        }

        guard let legacyData = Data(base64Encoded: hash),
              let legacyObject = try? JSONDecoder().decode(Object.self, from: legacyData),
              let normalizedLegacyData = canonicalJSONData(legacyObject) else {
            return false
        }
        return normalizedLegacyData == canonicalData
    }

    private static func canonicalSnapshotData(for record: EvaluationRecord) -> Data? {
        canonicalJSONData([
            "evaluationId": .string(record.evaluationId),
            "issuerId": .string(record.issuerId),
            "contextId": .string(record.contextId),
            "requesterId": record.requesterId.map { .string($0) } ?? .null,
            "score": .float(record.score),
            "threshold": .float(record.threshold),
            "decision": .string(record.decision),
            "reasons": .list(record.reasons.map { .string($0) }),
            "components": .object(record.components),
            "createdAt": .string(record.createdAt)
        ])
    }

    private static func canonicalJSONData(_ object: Object) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try? encoder.encode(object)
    }

    private static func evaluationRecordPrecedes(
        _ lhs: EvaluationRecord,
        _ rhs: EvaluationRecord
    ) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt < rhs.createdAt
        }
        if lhs.evaluationId != rhs.evaluationId {
            return lhs.evaluationId < rhs.evaluationId
        }
        let lhsKey = currentEvaluationKey(for: lhs)
        let rhsKey = currentEvaluationKey(for: rhs)
        if lhsKey != rhsKey {
            return lhsKey < rhsKey
        }
        return canonicalEvaluationData(lhs).lexicographicallyPrecedes(canonicalEvaluationData(rhs))
    }

    private static func canonicalEvaluationData(_ record: EvaluationRecord) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(record)) ?? Data()
    }

    private func stateSnapshot() -> StateSnapshot {
        withStateLock {
            StateSnapshot(
                policiesByContext: policiesByContext,
                issuersById: issuersById,
                attestationsById: attestationsById,
                evaluationCurrentByKey: evaluationCurrentByKey,
                evaluationHistory: evaluationHistory
            )
        }
    }

    /// The single durability boundary for accepted registry mutations (policy,
    /// issuer and attestation writes). It uses the resolver's plain snapshot
    /// path; when a read-back-verified persist exists, switch the one call
    /// below and decide there how a failed write is reported.
    ///
    /// Writes of this cell are taken one at a time. The snapshot is encoded
    /// when the write runs, so each write holds at least the mutation that
    /// asked for it, and a slower earlier write can not land after a newer one.
    ///
    /// A cell that is not declared persistent keeps its previous in-memory
    /// behaviour.
    ///
    /// `changedState` is false for an accepted call that left the registry as
    /// it was: a restated policy or issuer, a context that was already
    /// listed, a delete that found nothing. Such a call writes only when the
    /// stored snapshot does not hold the current state, so a host that
    /// restates its registry on every start does not rewrite the stored Cell,
    /// while a repeated call still repairs a write that failed before.
    private func persistAcceptedMutation(changedState: Bool = true) async {
        guard persistancy == .persistant else {
            return
        }
        guard unreadableStoredStateKeys.isEmpty else {
            // Memory holds less than the stored snapshot. Leave the stored
            // snapshot as it is instead of replacing it on the first write.
            CellBase.diagnosticLog(
                "TrustedIssuerCell \(uuid) did not persist an accepted mutation: stored state was unreadable (\(unreadableStoredStateKeys.joined(separator: ", ")))",
                domain: .lifecycle
            )
            return
        }
        guard let resolver = snapshotPersistingResolver() else {
            CellBase.diagnosticLog(
                "TrustedIssuerCell \(uuid) is persistent but has no resolver to persist an accepted mutation",
                domain: .lifecycle
            )
            return
        }
        await snapshotWriteGate.enter()
        if changedState == false, storedSnapshotHoldsCurrentState(resolver: resolver) {
            await snapshotWriteGate.leave()
            return
        }
        let persisted = await resolver.persistCellSnapshot(self)
        await snapshotWriteGate.leave()
        if persisted == false {
            CellBase.diagnosticLog(
                "TrustedIssuerCell \(uuid) could not persist an accepted mutation",
                domain: .lifecycle
            )
        }
    }

    /// Whether storage holds a snapshot of this cell whose registry state is
    /// the current one. Anything that can not be confirmed (no storage, no
    /// snapshot, unreadable or partly unreadable snapshot) counts as not
    /// holding it, so the caller writes.
    private func storedSnapshotHoldsCurrentState(resolver: CellResolver) -> Bool {
        guard let utility = resolver.tcUtility,
              case let .loaded(loaded) = utility.loadTypedEmitCellResult(with: uuid),
              let stored = loaded as? TrustedIssuerCell,
              stored.unreadableStoredStateKeys.isEmpty,
              let storedDigest = try? stored.canonicalStateDigest(),
              let currentDigest = try? canonicalStateDigest() else {
            return false
        }
        return storedDigest == currentDigest
    }

    /// The registry state in a canonical form: sorted keys, so two equal
    /// states give equal bytes in every process.
    private func canonicalStateDigest() throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(stateSnapshot())
    }

    /// The one place that chooses which resolver stores this cell. Today that
    /// is the process default, as for the other write-through cells; when a
    /// cell knows the resolver that holds it, return that one here.
    private func snapshotPersistingResolver() -> CellResolver? {
        CellBase.defaultCellResolver as? CellResolver
    }

    /// `issuer.addContext` is reserved for the cell owner. The caller has
    /// already passed `validateAccess`; this excludes Contract holders whose
    /// grant covers the `trustedIssuers` subtree.
    private func requesterIsCellOwner(_ requester: Identity) -> Bool {
        guard requester.uuid == owner.uuid else {
            return false
        }
        guard owner.signingPublicKeyFingerprint != nil else {
            return true
        }
        return requester.referencesSameSigningIdentity(as: owner)
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    private func finalizeRecord(
        evaluationId: String,
        issuerId: String,
        contextId: String,
        requesterId: String?,
        score: Double,
        threshold: Double,
        decision: String,
        reasons: [String],
        components: Object,
        createdAt: String
    ) -> EvaluationRecord {
        let reasonsValue = ValueType.list(reasons.map { .string($0) })
        let canonicalObject: Object = [
            "evaluationId": .string(evaluationId),
            "issuerId": .string(issuerId),
            "contextId": .string(contextId),
            "requesterId": requesterId.map { .string($0) } ?? .null,
            "score": .float(score),
            "threshold": .float(threshold),
            "decision": .string(decision),
            "reasons": reasonsValue,
            "components": .object(components),
            "createdAt": .string(createdAt)
        ]
        let snapshotHash: String = {
            guard let data = Self.canonicalJSONData(canonicalObject) else { return "" }
            return FlowHasher.sha256Hex(data)
        }()

        return EvaluationRecord(
            evaluationId: evaluationId,
            issuerId: issuerId,
            contextId: contextId,
            requesterId: requesterId,
            score: score,
            decision: decision,
            threshold: threshold,
            reasons: reasons,
            components: components,
            snapshotHash: snapshotHash,
            createdAt: createdAt
        )
    }

    private func sourceTrust(
        issuerId: String,
        contextId: String,
        maxDepth: Int,
        visited: Set<String>,
        state: StateSnapshot,
        now: Date
    ) -> Double {
        guard !visited.contains(issuerId),
              let issuer = state.issuersById[issuerId],
              let policy = state.policiesByContext[contextId],
              policy.status == "active",
              Self.issuerAllowsTrust(issuer, in: contextId, under: policy) else {
            return 0.0
        }
        let base = clamp(issuer.baseWeight)
        guard maxDepth > 0 else { return base }

        let incoming = state.attestationsById.values
            .filter { $0.subjectIssuerId == issuerId && $0.contextId == contextId && $0.status == "active" }
            .filter { attestationIsTimeValid($0, now: now) }
            .sorted(by: { lhs, rhs in
                if lhs.issuer == rhs.issuer {
                    return lhs.attestationId < rhs.attestationId
                }
                return lhs.issuer < rhs.issuer
            })
        if incoming.isEmpty {
            return base
        }

        let halfLife = max(1.0, state.policiesByContext[contextId]?.timeDecayHalfLifeDays ?? 180.0)
        var recursiveSum = 0.0
        for attestation in incoming {
            let sourceDepthTrust = sourceTrust(
                issuerId: attestation.issuer,
                contextId: contextId,
                maxDepth: maxDepth - 1,
                visited: visited.union([issuerId]),
                state: state,
                now: now
            )
            let freshness = freshnessFactor(attestation: attestation, now: now, halfLifeDays: halfLife)
            recursiveSum += clamp(attestation.weight) * sourceDepthTrust * freshness
        }
        let normalized = 1.0 - Foundation.exp(-recursiveSum)
        return clamp((0.6 * base) + (0.4 * normalized))
    }

    private func freshnessFactor(attestation: TrustAttestation, now: Date, halfLifeDays: Double) -> Double {
        let referenceDate: Date
        if let validFrom = attestation.validFrom, let parsed = parseDate(validFrom) {
            referenceDate = parsed
        } else {
            referenceDate = Date(timeIntervalSince1970: attestation.createdAt)
        }
        let ageDays = max(0.0, now.timeIntervalSince(referenceDate) / 86_400.0)
        let lambda = Foundation.log(2.0) / max(1.0, halfLifeDays)
        return clamp(Foundation.exp(-lambda * ageDays))
    }

    private func attestationIsTimeValid(_ attestation: TrustAttestation, now: Date) -> Bool {
        if let validFrom = attestation.validFrom, let date = parseDate(validFrom), now < date {
            return false
        }
        if let validUntil = attestation.validUntil, let date = parseDate(validUntil), now > date {
            return false
        }
        return true
    }

    /// nil: the credential has no subject validUntil. .some(nil): it has one
    /// that cannot be read (fails closed). .some(date): the signed end.
    private func subjectValidUntil(_ vcObject: Object) -> Date?? {
        guard case .object(let subject)? = vcObject["credentialSubject"],
              let raw = subject[OrganizationRoleCredential.Field.validUntil] else {
            return nil
        }
        guard case .string(let text) = raw else { return .some(nil) }
        if let date = ISO8601DateFormatter().date(from: text) { return .some(date) }
        // A plain date means the end of that day in UTC.
        let day = DateFormatter()
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = TimeZone(secondsFromGMT: 0)
        day.dateFormat = "yyyy-MM-dd"
        if let date = day.date(from: text) { return .some(date.addingTimeInterval(86_399)) }
        return .some(nil)
    }

    private func credentialTimeWindowValid(
        _ vcObject: Object,
        maximumCredentialAgeSeconds: Double?
    ) -> Bool {
        // These fields are not part of the current signed VCClaim wire model.
        // Reject rather than trusting mutable envelope metadata.
        if vcObject["validFrom"] != nil
            || vcObject["validUntil"] != nil
            || vcObject["expirationDate"] != nil {
            return false
        }
        guard let claimData = try? JSONEncoder().encode(vcObject),
              let claim = try? JSONDecoder().decode(VCClaim.self, from: claimData),
              let maximumCredentialAgeSeconds,
              maximumCredentialAgeSeconds.isFinite,
              maximumCredentialAgeSeconds > 0 else {
            return false
        }
        let now = Date()
        if claim.issuanceDate > now.addingTimeInterval(IdentitySigningChallenge.allowedClockSkew) {
            return false
        }
        if now.timeIntervalSince(claim.issuanceDate) > maximumCredentialAgeSeconds {
            return false
        }
        return true
    }

    private func revocationStatusAllows(_ vcObject: Object) -> Bool {
        guard case .object(let statusObject)? = vcObject["credentialStatus"] else {
            return false
        }
        if case .bool(let revoked)? = statusObject["revoked"] {
            return !revoked
        }
        if case .string(let status)? = statusObject["status"] {
            return status.lowercased() != "revoked"
        }
        return true
    }

    private func hasVCContext(_ vcObject: Object) -> Bool {
        guard let contextValue = vcObject["@context"] else { return false }
        switch contextValue {
        case .string(let context):
            return context.contains("credentials")
        case .list(let list):
            for value in list {
                if case .string(let context) = value, context.contains("credentials") {
                    return true
                }
            }
            return false
        default:
            return false
        }
    }

    private func hasType(_ typeValue: ValueType?, required: String) -> Bool {
        guard let typeValue else { return false }
        switch typeValue {
        case .string(let type):
            return type == required
        case .list(let list):
            return list.contains { value in
                if case .string(let type) = value {
                    return type == required
                }
                return false
            }
        default:
            return false
        }
    }

    private func issuerIdFromVC(_ vcObject: Object) -> String? {
        if case .string(let issuer)? = vcObject["issuer"] {
            return issuer
        }
        if case .object(let issuerObject)? = vcObject["issuer"] {
            if case .string(let issuer)? = issuerObject["id"] {
                return issuer
            }
        }
        return nil
    }

    private func subjectIdFromVC(_ vcObject: Object) -> String? {
        guard case .object(let subject)? = vcObject["credentialSubject"] else {
            return nil
        }
        if case .string(let id)? = subject["id"] {
            return id
        }
        return nil
    }

    private func compareValues(left: ValueType, op: String, right: ValueType) -> Bool {
        if let leftNumber = numericValue(left), let rightNumber = numericValue(right) {
            switch op {
            case "=",
                 "==":
                return leftNumber == rightNumber
            case "!=":
                return leftNumber != rightNumber
            case ">":
                return leftNumber > rightNumber
            case "<":
                return leftNumber < rightNumber
            case ">=":
                return leftNumber >= rightNumber
            case "<=":
                return leftNumber <= rightNumber
            default:
                return false
            }
        }

        if case .string(let leftString) = left, case .string(let rightString) = right {
            switch op {
            case "=", "==":
                return leftString == rightString
            case "!=":
                return leftString != rightString
            default:
                return false
            }
        }

        if case .bool(let leftBool) = left, case .bool(let rightBool) = right {
            switch op {
            case "=", "==":
                return leftBool == rightBool
            case "!=":
                return leftBool != rightBool
            default:
                return false
            }
        }
        return false
    }

    private func numericValue(_ value: ValueType) -> Double? {
        switch value {
        case .integer(let integer):
            return Double(integer)
        case .number(let number):
            return Double(number)
        case .float(let float):
            return float
        default:
            return nil
        }
    }

    private static func didMethod(of did: String) -> String? {
        guard did.hasPrefix("did:") else { return nil }
        let parts = did.split(separator: ":")
        guard parts.count >= 2 else { return nil }
        return "did:\(parts[1])"
    }

    private func stringValue(_ value: ValueType?) -> String? {
        guard let value else { return nil }
        if case .string(let string) = value {
            return string
        }
        return nil
    }

    private func boolValue(_ value: ValueType?, default defaultValue: Bool) -> Bool {
        guard let value else { return defaultValue }
        if case .bool(let result) = value {
            return result
        }
        return defaultValue
    }

    private func intValue(_ value: ValueType?) -> Int? {
        guard let value else { return nil }
        switch value {
        case .integer(let integer):
            return integer
        case .number(let number):
            return number
        case .float(let float):
            return Int(exactly: float)
        default:
            return nil
        }
    }

    private func doubleValue(_ value: ValueType?) -> Double? {
        guard let value else { return nil }
        switch value {
        case .float(let number):
            return number
        case .integer(let number):
            return Double(number)
        case .number(let number):
            return Double(number)
        case .string(let number):
            return Double(number)
        default:
            return nil
        }
    }

    private func registerContracts(requester: Identity) async {
        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.state",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [Self.stateSchema(), ExploreContract.schema(type: "string")],
                description: "Returns current trusted issuer state or a failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Returns the full trusted issuer state with counts and current collections.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.policies",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.policySchema()), ExploreContract.schema(type: "string")],
                description: "Returns trust policies or a failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists trust policies keyed by evaluation context.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.issuers",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.issuerSchema()), ExploreContract.schema(type: "string")],
                description: "Returns issuer profiles or a failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists issuer profiles known to the trust registry.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.attestations",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.attestationSchema()), ExploreContract.schema(type: "string")],
                description: "Returns trust attestations or a failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists trust attestations published for issuers.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.evaluations.current",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.evaluationSchema()), ExploreContract.schema(type: "string")],
                description: "Returns current evaluation records or a failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists the latest evaluation per issuer/context pair.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.evaluations.history",
            method: .get,
            input: .null,
            returns: ExploreContract.oneOfSchema(
                options: [ExploreContract.listSchema(item: Self.evaluationSchema()), ExploreContract.schema(type: "string")],
                description: "Returns historical evaluation records or a failure string."
            ),
            permissions: ["r---"],
            required: false,
            description: .string("Lists historical trust evaluation records.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.policy.upsert",
            method: .set,
            input: Self.policyUpsertSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.policySchema(), ExploreContract.schema(type: "string")],
                description: "Returns the stored trust policy or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Creates or updates a trust policy for a context.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.policy.delete",
            method: .set,
            input: Self.contextDeleteSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.removalResultSchema(idKey: "contextId"), ExploreContract.schema(type: "string")],
                description: "Returns context removal result or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Deletes a trust policy for a context.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.issuer.upsert",
            method: .set,
            input: Self.issuerUpsertSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.issuerSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the stored issuer profile or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Creates or updates a trusted issuer profile.")
        )

        await registerExploreContract(
            requester: requester,
            key: Self.issuerAddContextKey,
            method: .set,
            input: Self.issuerAddContextSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.issuerSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the merged issuer profile or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Adds one allowed context to an existing issuer profile without replacing it. Owner only.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.issuer.delete",
            method: .set,
            input: Self.issuerDeleteSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.removalResultSchema(idKey: "issuerId"), ExploreContract.schema(type: "string")],
                description: "Returns issuer removal result or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Deletes a trusted issuer profile.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.attestation.publish",
            method: .set,
            input: Self.attestationPublishSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.attestationSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the stored attestation or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Publishes a trust attestation for an issuer within a context.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.attestation.revoke",
            method: .set,
            input: Self.attestationRevokeSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.attestationSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the revoked attestation or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Revokes a previously published trust attestation.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.evaluate",
            method: .set,
            input: Self.evaluateSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.evaluationSchema(), ExploreContract.schema(type: "string")],
                description: "Returns the trust evaluation record or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Evaluates a candidate credential against issuer trust policy and attestations.")
        )

        await registerExploreContract(
            requester: requester,
            key: "trustedIssuers.evaluateSigned",
            method: .set,
            input: Self.signedEvaluateSchema(),
            returns: ExploreContract.oneOfSchema(
                options: [Self.signedEvaluationReceiptSchema(), ExploreContract.schema(type: "string")],
                description: "Returns a verifier-signed evaluation receipt or an error string."
            ),
            permissions: ["-w--"],
            required: true,
            description: .string("Evaluates a candidate credential and signs the exact evaluation with the TrustedIssuer verifier identity.")
        )
    }

    private static func claimSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "credentialType": ExploreContract.schema(type: "string"),
                "subjectPath": ExploreContract.schema(type: "string"),
                "operator": ExploreContract.schema(type: "string"),
                "expectedValue": ExploreContract.unknownSchema(description: "Expected value compared against the credential subject path.")
            ],
            requiredKeys: ["subjectPath", "operator", "expectedValue"],
            description: "Predicate used to test credential subject claims."
        )
    }

    private static func policySchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "contextId": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "claimSchema": claimSchema(),
                "threshold": ExploreContract.schema(type: "float"),
                "requireRevocationCheck": ExploreContract.schema(type: "bool"),
                "requireSubjectBinding": ExploreContract.schema(type: "bool"),
                "requireIndependentSources": ExploreContract.schema(type: "integer"),
                "maxGraphDepth": ExploreContract.schema(type: "integer"),
                "acceptedIssuerKinds": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "acceptedDidMethods": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "timeDecayHalfLifeDays": ExploreContract.schema(type: "float"),
                "maximumCredentialAgeSeconds": ExploreContract.schema(type: "float"),
                "status": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["contextId", "threshold", "maximumCredentialAgeSeconds", "status"],
            description: "Trust policy for a credential evaluation context."
        )
    }

    private static func issuerSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "issuerId": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "issuerKind": ExploreContract.schema(type: "string"),
                "baseWeight": ExploreContract.schema(type: "float"),
                "contexts": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "metadata": ExploreContract.schema(type: "object"),
                "status": ExploreContract.schema(type: "string"),
                "updatedAt": ExploreContract.schema(type: "float")
            ],
            requiredKeys: ["issuerId", "issuerKind", "baseWeight", "contexts", "status"],
            description: "Trusted issuer profile."
        )
    }

    private static func attestationSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "attestationId": ExploreContract.schema(type: "string"),
                "subjectIssuerId": ExploreContract.schema(type: "string"),
                "contextId": ExploreContract.schema(type: "string"),
                "statement": ExploreContract.schema(type: "string"),
                "weight": ExploreContract.schema(type: "float"),
                "scope": ExploreContract.schema(type: "string"),
                "audience": ExploreContract.schema(type: "string"),
                "validFrom": ExploreContract.schema(type: "string"),
                "validUntil": ExploreContract.schema(type: "string"),
                "evidenceRef": ExploreContract.schema(type: "string"),
                "issuer": ExploreContract.schema(type: "string"),
                "proof": ExploreContract.schema(type: "object"),
                "status": ExploreContract.schema(type: "string"),
                "createdAt": ExploreContract.schema(type: "float")
            ],
            requiredKeys: ["attestationId", "subjectIssuerId", "contextId", "weight", "issuer", "status"],
            description: "Trust attestation for an issuer within a context."
        )
    }

    private static func evaluationSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "evaluationId": ExploreContract.schema(type: "string"),
                "issuerId": ExploreContract.schema(type: "string"),
                "contextId": ExploreContract.schema(type: "string"),
                "requesterId": ExploreContract.schema(type: "string"),
                "score": ExploreContract.schema(type: "float"),
                "decision": ExploreContract.schema(type: "string"),
                "threshold": ExploreContract.schema(type: "float"),
                "reasons": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "components": ExploreContract.schema(type: "object"),
                "snapshotHash": ExploreContract.schema(type: "string"),
                "createdAt": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["evaluationId", "issuerId", "contextId", "score", "decision", "threshold", "reasons", "createdAt"],
            description: "Trust evaluation record for a credential candidate."
        )
    }

    private static func signedEvaluationReceiptSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "receiptFormat": ExploreContract.schema(type: "string"),
                "evaluation": evaluationSchema(),
                "verifier": ExploreContract.schema(type: "identity"),
                "verifierCellEndpoint": ExploreContract.schema(type: "string"),
                "evidenceBinding": ExploreContract.schema(type: "object"),
                "issuedAt": ExploreContract.schema(type: "string"),
                "validUntil": ExploreContract.schema(type: "string"),
                "signature": ExploreContract.schema(type: "data")
            ],
            requiredKeys: ["receiptFormat", "evaluation", "verifier", "verifierCellEndpoint", "evidenceBinding", "issuedAt", "validUntil", "signature"],
            description: "Portable verifier-signed TrustedIssuer evaluation receipt."
        )
    }

    private static func stateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "policyCount": ExploreContract.schema(type: "integer"),
                "issuerCount": ExploreContract.schema(type: "integer"),
                "attestationCount": ExploreContract.schema(type: "integer"),
                "evaluationCurrentCount": ExploreContract.schema(type: "integer"),
                "evaluationHistoryCount": ExploreContract.schema(type: "integer"),
                "supportedDidMethods": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "policies": ExploreContract.listSchema(item: policySchema()),
                "issuers": ExploreContract.listSchema(item: issuerSchema()),
                "attestations": ExploreContract.listSchema(item: attestationSchema()),
                "evaluationsCurrent": ExploreContract.listSchema(item: evaluationSchema())
            ],
            requiredKeys: ["policyCount", "issuerCount", "attestationCount", "evaluationCurrentCount", "evaluationHistoryCount", "supportedDidMethods"],
            description: "Current trusted issuer registry state."
        )
    }

    private static func policyUpsertSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "contextId": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "claimSchema": claimSchema(),
                "threshold": ExploreContract.schema(type: "float"),
                "requireRevocationCheck": ExploreContract.schema(type: "bool"),
                "requireSubjectBinding": ExploreContract.schema(type: "bool"),
                "requireIndependentSources": ExploreContract.schema(type: "integer"),
                "maxGraphDepth": ExploreContract.schema(type: "integer"),
                "acceptedIssuerKinds": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "acceptedDidMethods": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "timeDecayHalfLifeDays": ExploreContract.schema(type: "float"),
                "maximumCredentialAgeSeconds": ExploreContract.schema(type: "float"),
                "status": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["contextId", "maximumCredentialAgeSeconds"],
            description: "Creates or updates a trust policy."
        )
    }

    private static func issuerUpsertSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "issuerId": ExploreContract.schema(type: "string"),
                "displayName": ExploreContract.schema(type: "string"),
                "issuerKind": ExploreContract.schema(type: "string"),
                "baseWeight": ExploreContract.schema(type: "float"),
                "contexts": ExploreContract.listSchema(item: ExploreContract.schema(type: "string")),
                "metadata": ExploreContract.schema(type: "object"),
                "status": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["issuerId", "contexts"],
            description: "Creates or updates a trusted issuer profile."
        )
    }

    private static func attestationPublishSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "attestationId": ExploreContract.schema(type: "string"),
                "subjectIssuerId": ExploreContract.schema(type: "string"),
                "contextId": ExploreContract.schema(type: "string"),
                "statement": ExploreContract.schema(type: "string"),
                "weight": ExploreContract.schema(type: "float"),
                "scope": ExploreContract.schema(type: "string"),
                "audience": ExploreContract.schema(type: "string"),
                "validFrom": ExploreContract.schema(type: "string"),
                "validUntil": ExploreContract.schema(type: "string"),
                "evidenceRef": ExploreContract.schema(type: "string"),
                "issuer": ExploreContract.schema(type: "string"),
                "proof": ExploreContract.schema(type: "object")
            ],
            requiredKeys: ["subjectIssuerId", "contextId"],
            description: "Publishes an issuer trust attestation."
        )
    }

    private static func attestationRevokeSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "attestationId": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["attestationId"],
            description: "Revokes a trust attestation by identifier."
        )
    }

    private static func contextDeleteSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "contextId": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["contextId"],
            description: "Deletes a trust policy by context identifier."
        )
    }

    private static func issuerAddContextSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "issuerId": ExploreContract.schema(type: "string"),
                "contextId": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["issuerId", "contextId"],
            description: "Adds one allowed context to an existing issuer profile."
        )
    }

    private static func issuerDeleteSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "issuerId": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["issuerId"],
            description: "Deletes an issuer profile by issuer identifier."
        )
    }

    private static func removalResultSchema(idKey: String) -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                idKey: ExploreContract.schema(type: "string"),
                "removed": ExploreContract.schema(type: "bool")
            ],
            requiredKeys: [idKey, "removed"],
            description: "Removal result payload."
        )
    }

    private static func evaluateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "evaluationId": ExploreContract.schema(type: "string"),
                "issuerId": ExploreContract.schema(type: "string"),
                "contextId": ExploreContract.schema(type: "string"),
                "requesterId": ExploreContract.schema(type: "string"),
                "candidateVc": ExploreContract.schema(
                    type: "object",
                    description: "Candidate VC; maximum encoded JSON size is 1,048,576 bytes."
                ),
                "agreementCondition": ExploreContract.schema(
                    type: "object",
                    description: "Exact prove-condition snapshot bound into signed evaluation receipts."
                )
            ],
            requiredKeys: ["issuerId", "contextId", "candidateVc"],
            description: "Evaluates a candidate credential against trust policy; candidateVc is limited to 1 MiB of encoded JSON."
        )
    }

    private static func signedEvaluateSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "evaluationId": ExploreContract.schema(type: "string"),
                "issuerId": ExploreContract.schema(type: "string"),
                "contextId": ExploreContract.schema(type: "string"),
                "requesterId": ExploreContract.schema(type: "string"),
                "candidateVc": ExploreContract.schema(
                    type: "object",
                    description: "Candidate VC; maximum encoded JSON size is 1,048,576 bytes."
                ),
                "agreementCondition": ExploreContract.schema(
                    type: "object",
                    description: "Exact prove-condition snapshot bound into the signed receipt."
                )
            ],
            requiredKeys: ["issuerId", "contextId", "candidateVc", "agreementCondition"],
            description: "Evaluates a VC and binds the signed result to the exact credential, policy snapshot, requester, issuer, and agreement condition."
        )
    }

    private func stringList(_ value: ValueType?) -> [String] {
        guard let value else { return [] }
        switch value {
        case .string(let item):
            return item.isEmpty ? [] : [item]
        case .list(let values):
            return values.compactMap { listValue in
                if case .string(let item) = listValue, !item.isEmpty {
                    return item
                }
                return nil
            }
        default:
            return []
        }
    }

    private func objectValue(_ value: ValueType?) -> Object? {
        guard let value else { return nil }
        if case .object(let object) = value {
            return object
        }
        return nil
    }

    private func parseDate(_ value: String) -> Date? {
        ISO8601DateFormatter().date(from: value)
    }

    private func iso8601(_ value: Date) -> String {
        ISO8601DateFormatter().string(from: value)
    }

    private func clamp(_ value: Double, min minimum: Double = 0.0, max maximum: Double = 1.0) -> Double {
        Swift.min(maximum, Swift.max(minimum, value))
    }
}
