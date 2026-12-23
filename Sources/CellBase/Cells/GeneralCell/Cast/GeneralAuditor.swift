// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  File.swift
//  
//
//  Created by Kjetil Hustveit on 26/11/2022.
//

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

enum FlowSubscriptionStart {
    case ready(id: String, emitter: Emit, flight: FlowSubscriptionFlight)
    case pending(FlowSubscriptionFlight)
    case active
    case noEmitter
}

enum FlowSubscriptionEvent {
    case value(FlowElement)
    case completion
}

final class FlowSubscriptionFlight: @unchecked Sendable {
    private let lock = NSLock()
    private var resolution: Result<Void, Error>?
    private var waiters = [CheckedContinuation<Void, Error>]()

    func wait() async throws {
        try await withCheckedThrowingContinuation { continuation in
            lock.lock()
            if let resolution {
                lock.unlock()
                resume(continuation, with: resolution)
            } else {
                waiters.append(continuation)
                lock.unlock()
            }
        }
    }

    func resolve(_ result: Result<Void, Error>) {
        lock.lock()
        guard resolution == nil else {
            lock.unlock()
            return
        }
        resolution = result
        let continuations = waiters
        waiters.removeAll()
        lock.unlock()
        continuations.forEach { resume($0, with: result) }
    }

    private func resume(
        _ continuation: CheckedContinuation<Void, Error>,
        with result: Result<Void, Error>
    ) {
        switch result {
        case .success:
            continuation.resume()
        case .failure(let error):
            continuation.resume(throwing: error)
        }
    }
}

private final class FlowSubscriptionCancellationPayload: @unchecked Sendable {
    let continuation: AsyncStream<FlowSubscriptionEvent>.Continuation?
    let processor: Task<Void, Never>?
    let cancellable: AnyCancellable?

    init(
        continuation: AsyncStream<FlowSubscriptionEvent>.Continuation?,
        processor: Task<Void, Never>?,
        cancellable: AnyCancellable?
    ) {
        self.continuation = continuation
        self.processor = processor
        self.cancellable = cancellable
    }

    func cancel() {
        continuation?.finish()
        processor?.cancel()
        cancellable?.cancel()
    }
}

private final class FlowSubscriptionResources: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncStream<FlowSubscriptionEvent>.Continuation?
    private var processor: Task<Void, Never>?
    private var cancellable: AnyCancellable?
    private let overflowState: FlowBufferOverflowState

    init(
        continuation: AsyncStream<FlowSubscriptionEvent>.Continuation,
        processor: Task<Void, Never>,
        cancellable: AnyCancellable,
        overflowState: FlowBufferOverflowState
    ) {
        self.continuation = continuation
        self.processor = processor
        self.cancellable = cancellable
        self.overflowState = overflowState
    }

    func hasOverflowed() -> Bool {
        overflowState.didOverflow()
    }

    func beginInvalidation() {
        overflowState.invalidate()
    }

    func waitForForwardingToDrain() async {
        await overflowState.waitForForwardReservationsToDrain()
    }

    func finishExternalCancellation() async {
        let payload = takeCancellationPayload()
        if let payload {
            await Task.detached {
                payload.cancel()
            }.value
        }
    }

    private func takeCancellationPayload() -> FlowSubscriptionCancellationPayload? {
        lock.lock()
        guard continuation != nil || processor != nil || cancellable != nil else {
            lock.unlock()
            return nil
        }
        let payload = FlowSubscriptionCancellationPayload(
            continuation: continuation,
            processor: processor,
            cancellable: cancellable
        )
        self.continuation = nil
        self.processor = nil
        self.cancellable = nil
        lock.unlock()
        return payload
    }

    deinit {
        beginInvalidation()
        guard let payload = takeCancellationPayload() else { return }
        Task.detached {
            payload.cancel()
        }
    }
}

// Independent from UUID-wide owner removals. Match the signed condition
// by path/value rather than the per-template LookupCondition UUID.
struct AdmissionFactScope: Codable, Hashable, Sendable {
    let uuid: String
    let fingerprint: String
    let path: String

    init(invitation: GroupInvitation, path: String) {
        uuid = invitation.subjectUUID
        fingerprint = invitation.signingKeyFingerprint
        self.path = path
    }

    init?(_ identity: Identity, path: String) {
        guard let key = identity.signingPublicKeyFingerprint else { return nil }
        uuid = identity.uuid
        fingerprint = key
        self.path = path
    }

    func matches(_ identity: Identity) -> Bool {
        uuid == identity.uuid && fingerprint == identity.signingPublicKeyFingerprint
    }

    static func scopes(_ agreement: Agreement, for subject: Identity) -> [AdmissionFactScope] {
        agreement.conditions.compactMap {
            guard let lookup = $0 as? LookupCondition, case .bool(true) = lookup.expectedValue,
                  lookup.keypath.hasPrefix("target.") else { return nil }
            return AdmissionFactScope(subject, path: lookup.keypath)
        }
    }
}

actor GeneralAuditor {
    struct GroupState: Codable {
        var invitations: [GroupInvitation] = []
        var revokedKeys: [String: [String: TimeInterval]] = [:]

        func invitation(cell: String, uuid: String, fingerprint: String) -> GroupInvitation? {
            invitations.first {
                $0.matches(cell: cell, uuid: uuid, fingerprint: fingerprint)
            }
        }
    }

    struct AuthorizationSnapshot {
        var revision = 0
        var contracts: [Contract] = []
        var revokedBefore: [String: TimeInterval] = [:]
        var factCutoffs: [AdmissionFactScope: TimeInterval] = [:]
        var group: GroupState?

        // Populated only on a read by the cell that owns the verification policy.
        // A raw actor snapshot is never evidence of active membership.
        var members: [Identity] = []

        static func subjects(of contracts: [Contract]) -> [Identity] {
            var seen: [String: Set<String>] = [:]
            return contracts.compactMap { contract in
                let subject = contract.subject
                guard let key = subject.signingPublicKeyFingerprint,
                      seen[subject.uuid, default: []].insert(key).inserted else { return nil }
                return subject.publicIdentitySnapshot()
            }
        }

        func cutoff(for subject: Identity) -> TimeInterval {
            let key = subject.signingPublicKeyFingerprint ?? ""
            return max(revokedBefore[subject.uuid] ?? -.infinity,
                       group?.revokedKeys[subject.uuid]?[key] ?? -.infinity)
        }

        func permits(_ contract: Contract) -> Bool {
            contract.issuedAt > cutoff(for: contract.subject) &&
                AdmissionFactScope.scopes(contract.agreement, for: contract.subject).allSatisfy {
                    contract.issuedAt > (factCutoffs[$0] ?? -.infinity)
                }
        }
    }

    private var group: GroupState?
    private var subscribedFeeds: [String: AnyPublisher<FlowElement, Error>] = [:]
    private var pendingFlowSubscriptionIDs: [String: String] = [:]
    private var pendingFlowSubscriptionFlights: [String: FlowSubscriptionFlight] = [:]
    private var activeFlowSubscriptionIDs: [String: String] = [:]
    private var flowSubscriptionResources: [String: FlowSubscriptionResources] = [:]
    private var connectedCellEmitters: [String: Emit] = [:]
    // Session identifiers are wire metadata, never bearer credentials.
    private struct PendingAdmission {
        let session: AdmissionSession
        let target: Emit
        let subject: Identity
    }
    private var pendingAdmissions: [String: PendingAdmission] = [:]
    
    private var setValueForKeyPublisher: PassthroughSubject<SetValueState, Error>?
    
    func loadSubscribedFeedsForLabel(_ label: String) -> AnyPublisher<FlowElement, Error>? {
        return subscribedFeeds[label]
    }

    func beginFlowSubscription(for label: String) async -> FlowSubscriptionStart {
        if flowSubscriptionResources[label]?.hasOverflowed() == true {
            await clearFlowSubscription(
                for: label,
                pendingError: GeneralCellErrors.flowBufferOverflow
            )
        }
        guard let emitter = connectedCellEmitters[label] else {
            return .noEmitter
        }
        if let pendingFlight = pendingFlowSubscriptionFlights[label] {
            return .pending(pendingFlight)
        }
        guard subscribedFeeds[label] == nil,
              flowSubscriptionResources[label] == nil,
              activeFlowSubscriptionIDs[label] == nil else {
            return .active
        }
        let id = UUID().uuidString
        let flight = FlowSubscriptionFlight()
        pendingFlowSubscriptionIDs[label] = id
        pendingFlowSubscriptionFlights[label] = flight
        return .ready(id: id, emitter: emitter, flight: flight)
    }

    func isFlowSubscriptionCurrent(
        label: String,
        id: String,
        emitterUUID: String
    ) -> Bool {
        guard connectedCellEmitters[label]?.uuid == emitterUUID else {
            return false
        }
        return pendingFlowSubscriptionIDs[label] == id ||
            activeFlowSubscriptionIDs[label] == id
    }

    func installFlowSubscription(
        for label: String,
        id: String,
        emitterUUID: String,
        subscribedFeed: AnyPublisher<FlowElement, Error>,
        feedCancellable: AnyCancellable,
        eventProcessor: Task<Void, Never>,
        eventContinuation: AsyncStream<FlowSubscriptionEvent>.Continuation,
        overflowState: FlowBufferOverflowState
    ) async -> Bool {
        let resources = FlowSubscriptionResources(
            continuation: eventContinuation,
            processor: eventProcessor,
            cancellable: feedCancellable,
            overflowState: overflowState
        )
        guard pendingFlowSubscriptionIDs[label] == id,
              connectedCellEmitters[label]?.uuid == emitterUUID else {
            if pendingFlowSubscriptionIDs[label] == id {
                pendingFlowSubscriptionIDs.removeValue(forKey: label)
                pendingFlowSubscriptionFlights.removeValue(forKey: label)?.resolve(
                    .failure(CancellationError())
                )
            }
            resources.beginInvalidation()
            await resources.finishExternalCancellation()
            return false
        }
        let installed = overflowState.performIfNotOverflowed {
            subscribedFeeds[label] = subscribedFeed
            flowSubscriptionResources[label] = resources
            pendingFlowSubscriptionIDs.removeValue(forKey: label)
            let pendingFlight = pendingFlowSubscriptionFlights.removeValue(forKey: label)
            activeFlowSubscriptionIDs[label] = id
            pendingFlight?.resolve(.success(()))
        }
        guard installed else {
            pendingFlowSubscriptionIDs.removeValue(forKey: label)
            pendingFlowSubscriptionFlights.removeValue(forKey: label)?.resolve(
                .failure(GeneralCellErrors.flowBufferOverflow)
            )
            resources.beginInvalidation()
            await resources.finishExternalCancellation()
            return false
        }
        return true
    }

    func reserveFlowElementForwardIfCurrent(
        label: String,
        id: String,
        emitterUUID: String,
        overflowState: FlowBufferOverflowState
    ) -> FlowForwardReservation? {
        guard isFlowSubscriptionCurrent(
            label: label,
            id: id,
            emitterUUID: emitterUUID
        ) else {
            return nil
        }
        return overflowState.reserveForwardIfNotOverflowed()
    }

    func completeFlowSubscription(
        for label: String,
        id: String,
        emitterUUID: String
    ) async {
        guard isFlowSubscriptionCurrent(
            label: label,
            id: id,
            emitterUUID: emitterUUID
        ) else {
            return
        }
        await clearFlowSubscription(for: label)
    }

    func invalidateFlowSubscriptionAfterOverflow(
        label: String,
        id: String,
        emitterUUID: String
    ) async {
        guard isFlowSubscriptionCurrent(
            label: label,
            id: id,
            emitterUUID: emitterUUID
        ) else {
            return
        }
        await clearFlowSubscription(
            for: label,
            pendingError: GeneralCellErrors.flowBufferOverflow
        )
    }

    func cancelFlowSubscription(
        for label: String,
        pendingID: String? = nil,
        pendingError: Error = CancellationError()
    ) async {
        if let pendingID,
           pendingFlowSubscriptionIDs[label] != pendingID {
            return
        }
        await clearFlowSubscription(for: label, pendingError: pendingError)
    }

    private func clearFlowSubscription(
        for label: String,
        pendingError: Error = CancellationError()
    ) async {
        pendingFlowSubscriptionIDs.removeValue(forKey: label)
        let pendingFlight = pendingFlowSubscriptionFlights.removeValue(forKey: label)
        activeFlowSubscriptionIDs.removeValue(forKey: label)
        subscribedFeeds.removeValue(forKey: label)
        let resources = flowSubscriptionResources.removeValue(forKey: label)
        pendingFlight?.resolve(.failure(pendingError))
        guard let resources else { return }

        resources.beginInvalidation()
        let externalCancellation = Task.detached {
            await resources.finishExternalCancellation()
        }
        await resources.waitForForwardingToDrain()
        await externalCancellation.value
    }
    
    func getSetValueForKeyPulisher() -> PassthroughSubject<SetValueState, Error> {
        setValueForKeyPublisher = PassthroughSubject<SetValueState, Error>()
        return setValueForKeyPublisher!
    }
    
    func loadConnectedCellEmitterForLabel(_ label: String) -> Emit? {
        return connectedCellEmitters[label]
    }

    func connectEmitter(_ emitter: Emit, for label: String) async {
        let emitterChanged = connectedCellEmitters[label].map {
            ObjectIdentifier($0) != ObjectIdentifier(emitter)
        } ?? true
        connectedCellEmitters[label] = emitter
        if emitterChanged {
            await clearFlowSubscription(for: label)
        }
    }

    func disconnectEmitter(for label: String) async {
        connectedCellEmitters.removeValue(forKey: label)
        await clearFlowSubscription(for: label)
    }

    func connectedLabels() -> [String] {
        return connectedCellEmitters.keys.sorted()
    }
    
    func connectedEmitter(for uuid: String) -> Emit? {
        var emitter: Emit?
        for currentEmitter in connectedCellEmitters.values {
            if currentEmitter.uuid == uuid {
                emitter = currentEmitter
                break
            }
        }
        return emitter
    }
    func connectedLabel(for uuid: String) -> String? {
        var label: String?
        for (currentLabel, currentEmitter) in connectedCellEmitters {
            if currentEmitter.uuid == uuid {
                label = currentLabel
                break
            }
        }
        return label
    }

    func loadAdmissionSessionForLabel(_ label: String, subject: Identity) -> AdmissionSession? {
        guard let pending = pendingAdmissions[label],
              pending.subject.referencesSameSigningIdentity(as: subject) else { return nil }
        return pending.session
    }

    func admissionForRetry(id: String, principal: Identity, owner: Identity) -> (AdmissionSession, Emit)? {
        guard let pending = pendingAdmissions.values.first(where: { $0.session.id == id }),
              pending.subject.referencesSameSigningIdentity(as: principal) ||
                owner.referencesSameSigningIdentity(as: principal) else { return nil }
        return (pending.session, pending.target)
    }

    func storeAdmissionSession(_ session: AdmissionSession, target: Emit, subject: Identity) {
        pendingAdmissions[session.label] = PendingAdmission(session: session, target: target,
                                                             subject: subject.publicIdentitySnapshot())
    }

    func removeAdmissionSessionForLabel(_ label: String) {
        pendingAdmissions.removeValue(forKey: label)
    }

    private var contracts = [Contract]()
    private var authorizationRevision = 0
    private var factCutoffs: [AdmissionFactScope: TimeInterval] = [:]
    private var revokedBefore: [String: TimeInterval] = [:]
    private func addContract(_ contract: Contract) {
        contracts.removeAll(where: {
            $0.uuid == contract.uuid ||
                $0.authorizationDeduplicationKey == contract.authorizationDeduplicationKey
        })
        contracts.append(contract)
    }

    func changeGroup(restoring persisted: AuthorizationSnapshot,
                     _ change: (inout GroupState) -> Void) -> AuthorizationSnapshot {
        hydrateAuthorizationIfEmpty(from: persisted)
        var state = group ?? GroupState()
        change(&state)
        group = state
        authorizationRevision += 1
        return authorizationSnapshot()
    }

    func installAuthorization(
        contract: Contract,
        member _: Identity,
        restoring persisted: AuthorizationSnapshot,
        supersededByTemplateChange: Data? = nil
    ) -> AuthorizationSnapshot {
        hydrateAuthorizationIfEmpty(from: persisted)
        guard authorizationSnapshot().permits(contract) else {
            return authorizationSnapshot()
        }
        if contract.targetCellUUID != nil {
            let previous = contracts.filter { $0.subject.referencesSameSigningIdentity(as: contract.subject) && $0.targetCellUUID == contract.targetCellUUID }
            // A shorter template can require an earlier expiry. Only a newer
            // signature may replace the exact, now incompatible agreement.
            guard previous.allSatisfy({ prior in
                if prior.uuid == contract.uuid || prior.expiresAt < contract.expiresAt { return true }
                guard let supersededByTemplateChange, prior.issuedAt < contract.issuedAt else { return false }
                return (try? prior.signedContentDigest()) == supersededByTemplateChange
            }) else {
                return authorizationSnapshot()
            }
            contracts.removeAll { $0.subject.referencesSameSigningIdentity(as: contract.subject) && $0.targetCellUUID == contract.targetCellUUID }
        }
        addContract(contract)
        authorizationRevision += 1
        return authorizationSnapshot()
    }

    func observedContract(requiring scope: AdmissionFactScope, restoring persisted: AuthorizationSnapshot) -> Contract? {
        hydrateAuthorizationIfEmpty(from: persisted)
        return contracts.first {
            scope.matches($0.subject) && AdmissionFactScope.scopes($0.agreement, for: $0.subject).contains(scope)
        }
    }

    func endAgreements(
        requiring scope: AdmissionFactScope, at time: TimeInterval, observed: Contract,
        restoring persisted: AuthorizationSnapshot
    ) -> AuthorizationSnapshot? {
        hydrateAuthorizationIfEmpty(from: persisted)
        let affected = contracts.filter {
            scope.matches($0.subject) && AdmissionFactScope.scopes($0.agreement, for: $0.subject).contains(scope)
        }
        // A suspended check must not remove a replacement agreement.
        if !affected.contains(where: { $0.uuid == observed.uuid && $0.issuedAt == observed.issuedAt }) {
            return nil
        }
        guard let latest = affected.map(\.issuedAt).max() else { return nil }
        factCutoffs[scope] = max(time, latest, factCutoffs[scope]?.nextUp ?? -.infinity)
        contracts.removeAll { contract in
            scope.matches(contract.subject) && affected.contains { $0.uuid == contract.uuid }
        }
        authorizationRevision += 1
        return authorizationSnapshot()
    }

    func revokeInvitation(_ invitation: GroupInvitation, paths: [String], revokedAt: TimeInterval,
                          restoring persisted: AuthorizationSnapshot) -> AuthorizationSnapshot {
        hydrateAuthorizationIfEmpty(from: persisted)
        group?.invitations.removeAll { $0.id == invitation.id }
        authorizationRevision += 1
        for path in paths {
            let scope = AdmissionFactScope(invitation: invitation, path: path)
            if let observed = observedContract(requiring: scope, restoring: persisted) {
                _ = endAgreements(requiring: scope, at: revokedAt, observed: observed, restoring: persisted)
            } else {
                // Cover first signatures in flight, including legacy lookup paths.
                factCutoffs[scope] = max(revokedAt, factCutoffs[scope]?.nextUp ?? -.infinity)
            }
        }
        return authorizationSnapshot()
    }

    func removeAuthorization(
        subjectUUID: String,
        fingerprint: String? = nil,
        revokedAt: TimeInterval,
        restoring persisted: AuthorizationSnapshot
    ) -> AuthorizationSnapshot {
        hydrateAuthorizationIfEmpty(from: persisted)
        // Advance on every removal, including a frozen clock. Also cover any
        // currently installed contract timestamp, so removal cannot be undone
        // by replaying a locally reissued contract just beyond the prior cutoff.
        func matches(_ contract: Contract) -> Bool {
            contract.subject.uuid == subjectUUID &&
                (fingerprint == nil || contract.subject.signingPublicKeyFingerprint == fingerprint)
        }
        let installed = contracts.filter(matches).map(\.issuedAt).max() ?? -.infinity
        if let fingerprint {
            guard var state = group else { return authorizationSnapshot() }
            let previous = state.revokedKeys[subjectUUID]?[fingerprint]?.nextUp ?? -.infinity
            state.revokedKeys[subjectUUID, default: [:]][fingerprint] = max(revokedAt, previous, installed)
            group = state
        } else {
            let previous = revokedBefore[subjectUUID]?.nextUp ?? -.infinity
            revokedBefore[subjectUUID] = max(revokedAt, previous, installed)
        }
        group?.invitations.removeAll {
            $0.subjectUUID == subjectUUID && (fingerprint == nil || $0.signingKeyFingerprint == fingerprint)
        }
        contracts.removeAll(where: matches)
        authorizationRevision += 1
        return authorizationSnapshot()
    }

    func applyRevocation(_ command: ContractRevocation, cutoff: TimeInterval, restoring persisted: AuthorizationSnapshot) -> AuthorizationSnapshot? {
        hydrateAuthorizationIfEmpty(from: persisted)
        guard command.issuedAt > (revokedBefore[command.subjectUUID] ?? -.infinity),
              contracts.contains(where: {
                  $0.uuid == command.contractUUID && $0.agreement.uuid == command.agreementUUID &&
                  $0.subject.uuid == command.subjectUUID && $0.issuedAt <= command.issuedAt
              }) else { return nil }
        return removeAuthorization(subjectUUID: command.subjectUUID, revokedAt: max(command.issuedAt, cutoff), restoring: persisted)
    }

    func authorizationSnapshot(restoring persisted: AuthorizationSnapshot) -> AuthorizationSnapshot {
        hydrateAuthorizationIfEmpty(from: persisted)
        return authorizationSnapshot()
    }

    private func hydrateAuthorizationIfEmpty(from persisted: AuthorizationSnapshot) {
        guard authorizationRevision == 0, contracts.isEmpty, group == nil else { return }
        contracts = persisted.contracts
        revokedBefore = persisted.revokedBefore
        factCutoffs = persisted.factCutoffs
        group = persisted.group
        authorizationRevision = persisted.revision
    }

    // A synchronous effect here cannot interleave with actor revocation.
    func withAuthorizationSnapshot<T>(_ effect: (AuthorizationSnapshot) -> T) -> T {
        effect(authorizationSnapshot())
    }

    func authorizationSnapshot() -> AuthorizationSnapshot {
        AuthorizationSnapshot(revision: authorizationRevision, contracts: contracts,
                              revokedBefore: revokedBefore, factCutoffs: factCutoffs, group: group)
    }

    func auditorState() -> String {
        "connectedCellPublishers: \(connectedCellEmitters.count) subscribedFeeds: \(subscribedFeeds.count)"
    }
}
