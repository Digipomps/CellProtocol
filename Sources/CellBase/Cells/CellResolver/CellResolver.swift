// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import CombineHelpers
import Crypto

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif


/*
 Resolver scopes
 Register by uuid - must be initialised or serialized instance
 Register by name - named template - new instance for every request
 Register by name - named scoped template - new instance for each identity (or condition for scope)
  
 */

// Move this to a more sutable location
protocol CellResolverProtocolExt : CellResolverProtocol {
    func identityForCellReference(_ ref: CellReference)
    func cellForReference(_ ref: CellReference)
}

enum CellResolverError: Error {
    case noDefaultResolver
    case cellNotFound
    case identityNotFound
    case bridgeSetupError
    case unsupportedUrlScheme
    case failedToCreateUrlEndpoint(from: String)
    case insecureWebSocketNotAllowed(endpoint: String)
    case missingRemoteCellHostRegistration(host: String)
    case invalidRemoteCellReference(endpoint: String)
}

public enum CellSetupError: Error {
    case missingPersistanceUtility
    case persistedCellUnavailable
    case ownerAuthorityUnavailable
}

private enum IdentityUniqueOwnerAuthorityFailure: String {
    case storedSigningFingerprintMissing = "stored_signing_fingerprint_missing"
    case signingFingerprintMismatch = "signing_fingerprint_mismatch"
    case runtimeOwnerBindingFailed = "runtime_owner_binding_failed"
    case requesterSigningControlFailed = "requester_signing_control_failed"
}

private enum IdentityUniqueOwnerValidation {
    case valid
    case mismatchedReference
    case authorityUnproven(IdentityUniqueOwnerAuthorityFailure)
}

private enum PersonalCellPersistenceLoadError: Error {
    case missing
    case unavailable
    case ownerReferenceMismatch
}

public struct RemoteCellHostRoute: Sendable, Equatable {
    public enum SchemePreference: Sendable, Equatable {
        case automatic
        case ws
        case wss
    }

    public enum PathLayout: Sendable, Equatable {
        case endpointThenPublisherUUID
        case publisherUUIDThenEndpoint
    }

    public enum ConnectionSharing: Sendable, Equatable {
        /// Existing wire format: one physical connection per remote bridge.
        case dedicated
        /// Protocol v2: identity-bound physical session with logical channels.
        case multiplexedV2
    }

    public var websocketEndpoint: String
    public var schemePreference: SchemePreference
    public var pathLayout: PathLayout
    public var connectionSharing: ConnectionSharing

    public init(
        websocketEndpoint: String = "bridgehead",
        schemePreference: SchemePreference = .automatic,
        pathLayout: PathLayout = .endpointThenPublisherUUID,
        connectionSharing: ConnectionSharing = .dedicated
    ) {
        self.websocketEndpoint = websocketEndpoint
        self.schemePreference = schemePreference
        self.pathLayout = pathLayout
        self.connectionSharing = connectionSharing
    }
}

private struct RemoteCellHostRouteSnapshot: Sendable {
    let host: String
    let route: RemoteCellHostRoute
    let generation: UInt64
}

private struct ProvenRemoteBridgePrincipal: Sendable {
    let identityUUID: String
    let signingKeyFingerprint: String
    let homeVaultReference: String
    let requester: Identity
}

private struct RemoteCellBridgeCacheEntry {
    let emit: Emit
    let requester: Identity
    let host: String
}

private struct PendingRemoteCellBridgeTask {
    let id: UUID
    let task: Task<Emit, Error>
    let host: String
}

private enum RemoteCellBridgeRouteError: Error {
    case routeChanged
}

//Remember to keep track of instantiated Cell in local address space
public class CellResolver: CellResolverProtocol {
    /// Keeps the signing-challenge scope bounded while retaining a deterministic
    /// binding to the complete transport endpoint (including contract query data).
    public static func remoteBridgeAuthorityChallengeResource(
        for logicalEndpoint: String
    ) -> String {
        guard logicalEndpoint.count > IdentitySigningChallenge.maximumScopeCharacters else {
            return logicalEndpoint
        }
        let digest = Data(SHA256.hash(data: Data(logicalEndpoint.utf8)))
        let base64URL = digest.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "urn:cellprotocol:remote-bridge:endpoint:sha256:\(base64URL)"
    }

    var namedCellResolves = [String : CellResolve]()
    var loadCellFacilitators = [String : CellClusterFacilitator]()
    var resolverEmitter: FlowElementPusherCell? = nil
    private var resolverEmittersByIdentityUUID = [String: FlowElementPusherCell]()
    var transports = [String : BridgeTransportProtocol.Type]() // TODO: move this to auditor?
    private var remoteCellHostRoutes = [String : RemoteCellHostRoute]()
    private var remoteCellHostRouteGenerations = [String : UInt64]()
    /// Host policy: host -> named Cell -> the requester's own companion Cells
    /// that Cell reads on the same host. Exact names only, set by this process.
    private var remoteOwnedCompanionCells = [String : [String : [String]]]()
    /// Host policy: the identity domain the host registers those named Cells in.
    private var remoteOwnedCellDomains = [String : String]()
    /// Host policy: host -> named Cell -> the domain its concrete Cell carries,
    /// where that differs from the host's domain.
    private var remoteOwnedConcreteDomains = [String : [String : String]]()
    private var remoteCellBridgeCache = [String : RemoteCellBridgeCacheEntry]()
    private var pendingRemoteCellBridgeTasks = [String : PendingRemoteCellBridgeTask]()
#if DEBUG
    private var remoteRouteInstalledHookForTesting: (@Sendable (String, UInt64) async -> Void)?
#endif
    private var remoteBridgeCache = [String : Emit]()
    private var pendingRemoteBridgeTasks = [String : Task<Emit, Error>]()
    private var pendingRemoteBridgeTokens = [String: UUID]()
    // Cache eligibility and retained ownership are separate. A terminal bridge
    // still consumes count/key bytes until its physical transport and work return.
    private var retiringBridges = [ObjectIdentifier: (key: String, emit: Emit)]()
    // Caller holds stateLock.
    private func retainRetiringBridge(_ emit: Emit, key: String) {
        guard (emit as? BridgeBase)?.isFullyRetired != true else { return }
        retiringBridges[ObjectIdentifier(emit as AnyObject)] = (key, emit)
    }
    private func canAdmitBridgeKey(_ key: String) -> Bool {
        for (key, emit) in remoteBridgeCache where (emit as? BridgeBase)?.isRetired == true {
            retainRetiringBridge(emit, key: key)
        }
        for (key, entry) in remoteCellBridgeCache where (entry.emit as? BridgeBase)?.isRetired == true {
            retainRetiringBridge(entry.emit, key: key)
        }
        remoteBridgeCache = remoteBridgeCache.filter { (($0.value as? BridgeBase)?.isRetired != true) }
        remoteCellBridgeCache = remoteCellBridgeCache.filter { (($0.value.emit as? BridgeBase)?.isRetired != true) }
        retiringBridges = retiringBridges.filter { ($0.value.emit as? BridgeBase)?.isFullyRetired != true }
        let keys = Array(remoteBridgeCache.keys) + Array(remoteCellBridgeCache.keys)
            + Array(pendingRemoteBridgeTasks.keys) + Array(pendingRemoteCellBridgeTasks.keys)
            + retiringBridges.values.map { $0.key }
        return keys.count < 128 && key.utf8.count <= 64 * 1024 - keys.reduce(0) { $0 + $1.utf8.count }
    }
    private let remoteBridgeConnectionPool = BridgeConnectionPool()
    var auditor = ResolverAuditor()
    
    var connectCellCancellables = [String : AnyCancellable]() // used by push item
    private let stateLock = NSLock()
    private let lifecycleTracker = ResolverLifecycleTracker()
    private var lifecycleSweepTask: Task<Void, Never>?
    private var runtimeShadowTask: Task<Void, Never>?
    private var runtimeShadowManager: RuntimeLifecycleManager?
    private var runtimeShadowTimeSource: MonotonicTimeSource?
    private var runtimeShadowEnabled = false
    private var runtimeShadowNodeID = "local-node"
    private var runtimeShadowLeaseDurationTicks: UInt64 = 300
    private var runtimeShadowTickDurationNanoseconds: UInt64 = 1_000_000_000
    private var runtimeAuthority: RuntimeLifecycleAuthority?
    private var runtimeAuthorityBindings = [String: RuntimeLifecycleAuthorityResolveBinding]()
    private var runtimeAuthorityTask: Task<Void, Never>?
    public var runtimeAuthorityProcessingInterval: TimeInterval = 1.0
    public weak var lifecycleEventResponder: CellLifecycleEventResponder?
    public var lifecycleSweepInterval: TimeInterval = 1.0
    public var runtimeShadowSweepInterval: TimeInterval = 0.5
    
    public static let sharedInstance = CellResolver()
    public var tcUtility: TypedCellUtility?
    /// Owners whose EntityAnchor could not be found when entityUnique needed
    /// their link records; not searched again in this process.
    private var entityAnchorLookupMisses = Set<String>()
    /// The Identity that may administer shared names. Guarded by `stateLock`.
    private var scaffoldOwner: Identity?
    
    public struct Config {
        public let endpoint: String
        public let identity: Identity
    }

    private init() {
        startLifecycleSweepLoop()
    }

#if DEBUG
    /// Creates an isolated resolver for tests that exercise process-global
    /// runtime wiring without sharing named resolves or identity references.
    @_spi(Testing)
    public static func makeIsolatedForTesting() -> CellResolver {
        CellResolver()
    }
#endif

    deinit {
        lifecycleSweepTask?.cancel()
        runtimeShadowTask?.cancel()
        runtimeAuthorityTask?.cancel()
    }

    private func withStateLock<T>(_ block: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try block()
    }
    
    public func setResolverEmitter(_ emitter: FlowElementPusherCell, requester: Identity) async  throws {
        // validate permissions
        withStateLock {
            self.resolverEmitter = emitter
            resolverEmittersByIdentityUUID[requester.uuid] = emitter
            resolverEmittersByIdentityUUID[emitter.owner.uuid] = emitter
        }
        if runtimeShadowEnabled {
            enableRuntimeLifecycleShadowMode(
                nodeID: runtimeShadowNodeID,
                resolverEmitter: emitter,
                tickDurationNanoseconds: runtimeShadowTickDurationNanoseconds,
                processingInterval: runtimeShadowSweepInterval,
                leaseDurationTicks: runtimeShadowLeaseDurationTicks
            )
        }
    }

    public func enableRuntimeLifecycleShadowMode(
        nodeID: String,
        resolverEmitter: FlowElementPusherCell? = nil,
        tickDurationNanoseconds: UInt64 = 1_000_000_000,
        processingInterval: TimeInterval = 0.5,
        leaseDurationTicks: UInt64 = 300
    ) {
        runtimeShadowEnabled = true
        runtimeShadowNodeID = nodeID.isEmpty ? "local-node" : nodeID
        runtimeShadowTickDurationNanoseconds = max(1, tickDurationNanoseconds)
        runtimeShadowSweepInterval = max(0.1, processingInterval)
        runtimeShadowLeaseDurationTicks = max(1, leaseDurationTicks)

        let fallbackEmitter = withStateLock { self.resolverEmitter }
        let selectedEmitter = resolverEmitter ?? fallbackEmitter
        let effectSink: RuntimeLifecycleEffectSink
        let metricsSink: RuntimeLifecycleMetricsSink
        if let selectedEmitter {
            effectSink = RuntimeLifecycleFlowEventSink(emitter: selectedEmitter)
            metricsSink = RuntimeLifecycleFlowMetricsSink(emitter: selectedEmitter)
        } else {
            effectSink = RuntimeNoopLifecycleEffectSink()
            metricsSink = RuntimeNoopLifecycleMetricsSink()
        }

        let timeSource = SystemMonotonicTimeSource(tickDurationNanoseconds: runtimeShadowTickDurationNanoseconds)
        runtimeShadowTimeSource = timeSource
        runtimeShadowManager = RuntimeLifecycleManager(
            timeSource: timeSource,
            effectSink: effectSink,
            metricsSink: metricsSink
        )
        startRuntimeShadowLoop()
    }

    public func disableRuntimeLifecycleShadowMode() {
        runtimeShadowEnabled = false
        runtimeShadowTask?.cancel()
        runtimeShadowTask = nil
        runtimeShadowManager = nil
        runtimeShadowTimeSource = nil
    }

    // MARK: Runtime lifecycle authority (P1, opt-in per resolve)

    /// Makes the runtime lifecycle authoritative for the named resolves. Cells
    /// resolved through these names are registered with `authority` (TTL from
    /// the binding's resource class, never non-expiring) and are not tracked by
    /// the legacy `ResolverLifecycleTracker` sweep or the P0 shadow manager.
    /// Other resolves keep their existing behaviour.
    ///
    /// The authority's persistence adapter must be rooted at
    /// `CellBase.documentRootPath`: storage locations are registered as
    /// `<uuid>` and `CellsContainer/<uuid>` relative to that root, matching the
    /// legacy delete path.
    public func enableRuntimeLifecycleAuthority(
        _ authority: RuntimeLifecycleAuthority,
        bindings: [String: RuntimeLifecycleAuthorityResolveBinding],
        processingInterval: TimeInterval = 1.0,
        startProcessingLoop: Bool = true
    ) async {
        withStateLock {
            runtimeAuthority = authority
            runtimeAuthorityBindings = bindings
            runtimeAuthorityProcessingInterval = max(0.05, processingInterval)
        }
        await authority.setHardDeleteObserver { [weak self] receipt in
            guard let self else { return }
            await self.auditor.evictCellInstance(uuid: receipt.resourceID)
            await self.auditor.forgetDeletedCell(uuid: receipt.resourceID)
            await self.lifecycleTracker.untrackCell(uuid: receipt.resourceID)
            await self.lifecycleTracker.untrackPersistedCell(uuid: receipt.resourceID)
        }
        runtimeAuthorityTask?.cancel()
        runtimeAuthorityTask = nil
        if startProcessingLoop {
            runtimeAuthorityTask = Task { [weak self] in
                while !Task.isCancelled {
                    guard let self else { return }
                    let interval = max(0.05, self.runtimeAuthorityProcessingInterval)
                    try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                    guard let authority = self.withStateLock({ self.runtimeAuthority }) else { continue }
                    try? await authority.processDue()
                }
            }
        }
    }

    public func disableRuntimeLifecycleAuthority() async {
        runtimeAuthorityTask?.cancel()
        runtimeAuthorityTask = nil
        let authority = withStateLock { () -> RuntimeLifecycleAuthority? in
            let current = runtimeAuthority
            runtimeAuthority = nil
            runtimeAuthorityBindings = [:]
            return current
        }
        await authority?.setHardDeleteObserver(nil)
    }

    public func runtimeLifecycleAuthorityBinding(forResolveName name: String) -> RuntimeLifecycleAuthorityResolveBinding? {
        withStateLock { runtimeAuthorityBindings[name] }
    }

#if DEBUG
    /// Whether the legacy tracker currently tracks `uuid` (memory, persisted).
    @_spi(Testing)
    public func legacyLifecycleTrackingStateForTesting(uuid: String) async -> (memory: Bool, persisted: Bool) {
        await lifecycleTracker.trackingStateForTesting(uuid: uuid)
    }
#endif

    /// Registers `cell` with the runtime authority when its resolve opted in.
    /// Returns `true` when the authority owns the lifecycle (legacy is skipped).
    private func registerWithRuntimeAuthorityIfOptedIn(
        cell: Emit,
        resolve: CellResolve,
        identity: Identity?
    ) async -> Bool {
        let (authority, binding) = withStateLock {
            (runtimeAuthority, runtimeAuthorityBindings[resolve.name])
        }
        guard let authority, let binding else {
            return false
        }
        if await authority.isAuthoritative(for: cell.uuid) {
            return true
        }
        let agreementOwner = cell.agreementTemplate.owner.uuid
        let ownerUUID = agreementOwner.isEmpty ? (identity?.uuid ?? "") : agreementOwner
        let descriptor = RuntimeResourceDescriptor(
            resourceID: cell.uuid,
            resourceClass: binding.resourceClass,
            ownerIdentityUUID: ownerUUID,
            isTestData: binding.isTestData,
            storageLocations: [cell.uuid, "CellsContainer/\(cell.uuid)"]
        )
        do {
            try await authority.register(descriptor, ttlOverrideTicks: binding.ttlOverrideTicks)
        } catch RuntimeLifecycleAuthorityError.alreadyRegistered {
            return true
        } catch {
            CellBase.diagnosticLog(
                "Runtime lifecycle authority refused \(cell.uuid): \(error)",
                domain: .lifecycle
            )
            // Opted-in resolves never fall back to legacy tracking.
            return true
        }
        return true
    }

    public func setCellLifecycleEventResponder(_ responder: CellLifecycleEventResponder?) {
        self.lifecycleEventResponder = responder
    }

    public func extendCellTTL(uuid: String, by seconds: TimeInterval) async -> Bool {
        await lifecycleTracker.extendMemoryTTL(uuid: uuid, by: seconds)
    }

    public func extendPersistedCellTTL(uuid: String, by seconds: TimeInterval) async -> Bool {
        await lifecycleTracker.extendPersistedDataTTL(uuid: uuid, by: seconds)
    }

    public func performLifecycleSweepNow() async {
        await performLifecycleSweep()
    }

    private func startLifecycleSweepLoop() {
        lifecycleSweepTask?.cancel()
        lifecycleSweepTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { return }
                let interval = max(0.2, self.lifecycleSweepInterval)
                let nanoseconds = UInt64(interval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                await self.performLifecycleSweep()
            }
        }
    }

    private func startRuntimeShadowLoop() {
        runtimeShadowTask?.cancel()
        runtimeShadowTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self = self else { return }
                let interval = max(0.1, self.runtimeShadowSweepInterval)
                let nanoseconds = UInt64(interval * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                guard self.runtimeShadowEnabled else { continue }
                guard let manager = self.runtimeShadowManager else { continue }
                do {
                    try await manager.processDueExpiries()
                } catch {
                    continue
                }
            }
        }
    }

    private func performLifecycleSweep() async {
        let dueEvents = await lifecycleTracker.dueEvents()
        for dueEvent in dueEvents {
            await handleLifecycleDueEvent(dueEvent)
        }
    }

    private func handleLifecycleDueEvent(_ dueEvent: CellLifecycleDueEvent) async {
        switch dueEvent {
        case .memoryWarning(let record, let remaining):
            let event = CellLifecycleEvent(
                type: .memoryTTLWarning,
                uuid: record.uuid,
                endpoint: record.endpoint,
                identityUUID: record.identityUUID,
                recipientIdentityUUIDs: record.alertRecipientIdentityUUIDs,
                secondsRemaining: remaining,
                memoryTTL: record.policy.memoryTTL,
                persistedDataTTL: record.policy.persistedDataTTL
            )
            let response = await resolveLifecycleResponse(for: event)
            switch response {
            case .extendMemoryTTL(let seconds):
                _ = await lifecycleTracker.extendMemoryTTL(uuid: record.uuid, by: seconds)
            case .extendPersistedDataTTL(let seconds):
                _ = await lifecycleTracker.extendPersistedDataTTL(uuid: record.uuid, by: seconds)
            case .persistAndUnload:
                await evictCellFromMemory(record: record, persistBeforeUnload: true)
            case .unloadFromMemory:
                await evictCellFromMemory(record: record, persistBeforeUnload: false)
            default:
                break
            }
        case .memoryExpired(let record):
            let event = CellLifecycleEvent(
                type: .memoryTTLExpired,
                uuid: record.uuid,
                endpoint: record.endpoint,
                identityUUID: record.identityUUID,
                recipientIdentityUUIDs: record.alertRecipientIdentityUUIDs,
                secondsRemaining: 0,
                memoryTTL: record.policy.memoryTTL,
                persistedDataTTL: record.policy.persistedDataTTL
            )
            let response = await resolveLifecycleResponse(for: event)
            switch response {
            case .extendMemoryTTL(let seconds):
                _ = await lifecycleTracker.extendMemoryTTL(uuid: record.uuid, by: seconds)
            case .persistAndUnload:
                await evictCellFromMemory(record: record, persistBeforeUnload: true)
            case .unloadFromMemory:
                await evictCellFromMemory(record: record, persistBeforeUnload: false)
            case .useDefaultAction:
                switch record.policy.memoryExpiryAction {
                case .notifyOnly:
                    break
                case .unloadFromMemory:
                    await evictCellFromMemory(record: record, persistBeforeUnload: false)
                case .persistAndUnload:
                    await evictCellFromMemory(record: record, persistBeforeUnload: true)
                }
            default:
                break
            }
        case .persistedDataExpired(let record):
            let event = CellLifecycleEvent(
                type: .persistedDataTTLExpired,
                uuid: record.uuid,
                endpoint: record.endpoint,
                identityUUID: record.identityUUID,
                recipientIdentityUUIDs: record.alertRecipientIdentityUUIDs,
                secondsRemaining: 0,
                persistedDataTTL: record.persistedDataTTL,
                requiresAction: true,
                availableResponses: [
                    "extendPersistedDataTTL",
                    "deletePersistedData",
                    "ignore"
                ]
            )
            let response = await resolveLifecycleResponse(for: event)
            let shouldDelete: Bool
            switch response {
            case .extendPersistedDataTTL(let seconds):
                _ = await lifecycleTracker.extendPersistedDataTTL(uuid: record.uuid, by: seconds)
                shouldDelete = false
            case .ignore:
                shouldDelete = false
            case .deletePersistedData:
                shouldDelete = true
            case .useDefaultAction:
                shouldDelete = record.persistedDataExpiryAction == .deletePersistedData
            default:
                shouldDelete = false
            }
            if shouldDelete {
                let deleted = deletePersistedCellData(uuid: record.uuid)
                if deleted {
                    await auditor.forgetDeletedCell(uuid: record.uuid)
                    await lifecycleTracker.untrackPersistedCell(uuid: record.uuid)
                    await syncRuntimeShadowDeleteIfNeeded(uuid: record.uuid)
                    publishLifecycleEvent(
                        CellLifecycleEvent(
                            type: .persistedDataDeleted,
                            uuid: record.uuid,
                            endpoint: record.endpoint,
                            identityUUID: record.identityUUID,
                            recipientIdentityUUIDs: record.alertRecipientIdentityUUIDs
                        )
                    )
                }
            }
        }
    }

    private func resolveLifecycleResponse(for event: CellLifecycleEvent) async -> CellLifecycleEventResponse {
        publishLifecycleEvent(event)
        guard let responder = lifecycleEventResponder else {
            return .useDefaultAction
        }
        return await responder.resolver(self, didReceive: event)
    }

    private func publishLifecycleEvent(_ event: CellLifecycleEvent) {
        let emitters = lifecycleEmitters(for: event.recipientIdentityUUIDs)
        guard !emitters.isEmpty else {
            return
        }
        var payload: Object = [
            "type": .string(event.type.rawValue),
            "uuid": .string(event.uuid),
            "timestamp": .float(event.timestamp.timeIntervalSince1970)
        ]
        if let endpoint = event.endpoint {
            payload["endpoint"] = .string(endpoint)
        }
        if let identityUUID = event.identityUUID {
            payload["identityUUID"] = .string(identityUUID)
        }
        if let secondsRemaining = event.secondsRemaining {
            payload["secondsRemaining"] = .float(secondsRemaining)
        }
        if let memoryTTL = event.memoryTTL {
            payload["memoryTTL"] = .float(memoryTTL)
        }
        if let persistedDataTTL = event.persistedDataTTL {
            payload["persistedDataTTL"] = .float(persistedDataTTL)
        }
        if let requiresAction = event.requiresAction {
            payload["requiresAction"] = .bool(requiresAction)
        }
        if let availableResponses = event.availableResponses {
            payload["availableResponses"] = .list(availableResponses.map { .string($0) })
        }
        if let recipientIdentityUUIDs = event.recipientIdentityUUIDs {
            payload["recipientIdentityUUIDs"] = .list(recipientIdentityUUIDs.map { .string($0) })
        }
        var flowElement = FlowElement(
            title: "Resolver lifecycle event",
            content: .object(payload),
            properties: FlowElement.Properties(type: .event, contentType: .object)
        )
        flowElement.topic = "lifecycle"
        for emitter in emitters {
            emitter.pushFlowElement(flowElement, requester: emitter.owner)
        }
    }

    private func lifecycleEmitters(for recipientIdentityUUIDs: [String]?) -> [FlowElementPusherCell] {
        let (snapshotResolverEmitter, snapshotEmittersByIdentityUUID) = withStateLock {
            (resolverEmitter, resolverEmittersByIdentityUUID)
        }

        guard let recipientIdentityUUIDs, !recipientIdentityUUIDs.isEmpty else {
            guard let snapshotResolverEmitter else {
                return []
            }
            return [snapshotResolverEmitter]
        }

        var emittersByReference = [ObjectIdentifier: FlowElementPusherCell]()
        for identityUUID in recipientIdentityUUIDs {
            if let emitter = snapshotEmittersByIdentityUUID[identityUUID] {
                emittersByReference[ObjectIdentifier(emitter)] = emitter
            }
        }

        if let snapshotResolverEmitter,
           recipientIdentityUUIDs.contains(snapshotResolverEmitter.owner.uuid) {
            emittersByReference[ObjectIdentifier(snapshotResolverEmitter)] = snapshotResolverEmitter
        }

        return Array(emittersByReference.values)
    }

    private func evictCellFromMemory(record: TrackedCellLifecycleRecord, persistBeforeUnload: Bool) async {
        let cell = await auditor.loadCellInstance(forUUID: record.uuid)
        if persistBeforeUnload, let cell {
            let outcome = await persistCellOutcome(
                cell,
                preferredTypeName: record.cellTypeName,
                fallbackOwnerIdentityUUID: record.identityUUID
            )
            if outcome == .writeFailed {
                // Unloading now would lose the only up-to-date copy. Keep it for
                // one more memory period and try again then (one deadline, no loop).
                let retryAfter = max(record.policy.memoryTTL ?? 60, 1)
                _ = await lifecycleTracker.extendMemoryTTL(uuid: record.uuid, by: retryAfter)
                CellBase.diagnosticLog(
                    "Keeping Cell \(record.uuid) in memory: persisting before unload failed; next attempt in \(Int(retryAfter)) s",
                    domain: .lifecycle
                )
                return
            }
        }
        await auditor.evictCellInstance(uuid: record.uuid)
        await lifecycleTracker.untrackCell(uuid: record.uuid)
        if record.persistancy == .persistant {
            await lifecycleTracker.touchPersistedCell(uuid: record.uuid)
        }
        await syncRuntimeShadowUnloadIfNeeded(
            uuid: record.uuid,
            persistedSnapshotAvailable: record.persistancy == .persistant || persistBeforeUnload
        )
        publishLifecycleEvent(
            CellLifecycleEvent(
                type: .memoryEvicted,
                uuid: record.uuid,
                endpoint: record.endpoint,
                identityUUID: record.identityUUID,
                recipientIdentityUUIDs: record.alertRecipientIdentityUUIDs
            )
        )
    }

    /// Writes the current state of a declared-persistent Cell without evicting it.
    ///
    /// Mutation owners call this at a durability boundary when acknowledging a
    /// write before the normal lifecycle TTL has elapsed. The resolver retains
    /// ownership of runtime-readiness checks, type naming, encryption policy and
    /// persisted-lifecycle tracking.
    @discardableResult
    public func persistCellSnapshot(_ cell: Emit) async -> Bool {
        guard cell.persistancy == .persistant else {
            return false
        }
        return await persistCellIfPossible(cell)
    }

    /// False when a restart could bring back access the owner has withdrawn.
    /// Only the live instance may store itself: an older copy would overwrite
    /// newer data.
    func storeWithdrawnAccess(of cell: Emit) async -> Bool {
        guard cell.persistancy == .persistant, tcUtility != nil else { return true }
        if await auditor.loadCellInstance(forUUID: cell.uuid) === cell {
            return await persistCellIfPossible(cell)
        }
        // Hosts that keep their own storage work on Cells this resolver never stored.
        if case .missing = await loadTypedEmitCellResult(with: cell.uuid) { return true }
        return false
    }

    private enum PersistOutcome: Equatable {
        case written
        case notPersisted
        case writeFailed
    }

    @discardableResult
    private func persistCellIfPossible(
        _ cell: Emit,
        preferredTypeName: String? = nil,
        fallbackOwnerIdentityUUID: String? = nil
    ) async -> Bool {
        await persistCellOutcome(
            cell,
            preferredTypeName: preferredTypeName,
            fallbackOwnerIdentityUUID: fallbackOwnerIdentityUUID
        ) == .written
    }

    private func persistCellOutcome(
        _ cell: Emit,
        preferredTypeName: String? = nil,
        fallbackOwnerIdentityUUID: String? = nil
    ) async -> PersistOutcome {
        do {
            _ = try await prepareCellForRuntime(cell)
        } catch {
            CellBase.diagnosticLog(
                "Refused to persist Cell \(cell.uuid) before runtime readiness: \(error)",
                domain: .lifecycle
            )
            return .notPersisted
        }
        guard let tcUtility = self.tcUtility,
              let codableEmit = cell as? Codable else {
            return .notPersisted
        }
        let typeName = preferredTypeName ?? typeNameFromRuntime(type(of: cell))
        await ensurePersistedCellMasterKeyLoaded()
        let writeOptions = persistenceWriteOptions(
            for: cell,
            fallbackOwnerIdentityUUID: fallbackOwnerIdentityUUID
        )
        do {
            try tcUtility.storeAsTypedCellChecked(
                cellName: typeName,
                cell: codableEmit,
                uuid: cell.uuid,
                options: writeOptions
            )
        } catch {
            return .writeFailed
        }
        await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
        return .written
    }

    private func deletePersistedCellData(uuid: String) -> Bool {
        guard let documentRootPath = CellBase.documentRootPath else {
            return false
        }
        let fileManager = FileManager.default
        let documentRootURL = URL(fileURLWithPath: documentRootPath)
        let candidates = [
            documentRootURL.appendingPathComponent(uuid),
            documentRootURL.appendingPathComponent("CellsContainer").appendingPathComponent(uuid)
        ]

        var didDelete = false
        var visited = Set<String>()
        for candidate in candidates {
            if visited.contains(candidate.path) {
                continue
            }
            visited.insert(candidate.path)
            if fileManager.fileExists(atPath: candidate.path) {
                do {
                    try fileManager.removeItem(at: candidate)
                    didDelete = true
                } catch {
                    print("Failed deleting persisted cell data at: \(candidate.path) error: \(error)")
                }
            }
        }
        return didDelete
    }

    private func applyLifecycleTrackingIfNeeded(
        cell: Emit,
        resolve: CellResolve?,
        endpoint: String?,
        identity: Identity?,
        typeName: String? = nil
    ) async {
        if let resolve,
           await registerWithRuntimeAuthorityIfOptedIn(cell: cell, resolve: resolve, identity: identity) {
            return
        }
        guard let resolve,
              let policy = resolve.lifecyclePolicy else {
            return
        }
        let runtimeTypeName = typeName ?? typeNameFromRuntime(type(of: cell))
        let alertRecipients = lifecycleAlertRecipients(
            for: cell,
            fallbackIdentityUUID: identity?.uuid
        )
        let fundingMetadata = lifecycleFundingMetadata(for: cell)
        await lifecycleTracker.trackCell(
            uuid: cell.uuid,
            endpoint: endpoint,
            identityUUID: identity?.uuid,
            persistancy: cell.persistancy,
            cellTypeName: runtimeTypeName,
            alertRecipientIdentityUUIDs: alertRecipients,
            deleteIfUnfunded: fundingMetadata.deleteIfUnfunded,
            fundedUntilTick: fundingMetadata.fundedUntilTick,
            fundingEnforced: fundingMetadata.fundingEnforced,
            policy: policy
        )
        await syncRuntimeShadowLifecycleIfNeeded(
            cell: cell,
            policy: policy,
            loadedInMemory: true
        )
    }

    private func lifecycleAlertRecipients(
        for cell: Emit,
        fallbackIdentityUUID: String?
    ) -> [String] {
        var recipients = Set<String>()
        let agreement = cell.agreementTemplate

        let ownerUUID = agreement.owner.uuid
        if !ownerUUID.isEmpty {
            recipients.insert(ownerUUID)
        }
        if let fallbackIdentityUUID, !fallbackIdentityUUID.isEmpty {
            recipients.insert(fallbackIdentityUUID)
        }

        for condition in agreement.conditions {
            guard let accessCondition = condition as? LifecycleAlertAccessCondition else {
                continue
            }
            for allowedIdentityUUID in accessCondition.allowedIdentityUUIDs where !allowedIdentityUUID.isEmpty {
                recipients.insert(allowedIdentityUUID)
            }
            if accessCondition.includeSignatories {
                for signatory in agreement.signatories where !signatory.uuid.isEmpty {
                    recipients.insert(signatory.uuid)
                }
            }
        }

        return recipients.sorted()
    }

    private func lifecycleFundingMetadata(for cell: Emit) -> (
        deleteIfUnfunded: Bool,
        fundedUntilTick: UInt64?,
        fundingEnforced: Bool
    ) {
        var fundingCondition: LifecycleFundingCondition?
        var coldStorageCondition: ColdStorageCondition?
        for condition in cell.agreementTemplate.conditions {
            if let funding = condition as? LifecycleFundingCondition {
                fundingCondition = funding
                continue
            }
            if let coldStorage = condition as? ColdStorageCondition {
                coldStorageCondition = coldStorage
            }
        }

        guard let fundingCondition else {
            return (deleteIfUnfunded: false, fundedUntilTick: nil, fundingEnforced: false)
        }

        return (
            deleteIfUnfunded: coldStorageCondition?.deleteIfUnfunded ?? true,
            fundedUntilTick: fundingCondition.fundedUntilTick,
            fundingEnforced: true
        )
    }

    private func touchLifecycle(for cell: Emit) async {
        await lifecycleTracker.touchCell(uuid: cell.uuid)
        if cell.persistancy == .persistant {
            await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
        }
    }

    private func syncRuntimeShadowLifecycleIfNeeded(
        cell: Emit,
        policy: CellLifecyclePolicy,
        loadedInMemory: Bool
    ) async {
        guard runtimeShadowEnabled else {
            return
        }
        guard let manager = runtimeShadowManager else {
            return
        }
        guard let runtimePolicy = runtimeLifecyclePolicy(from: policy) else {
            return
        }

        let cellID = RuntimeCellID(cell.uuid)
        if let _ = await manager.readState(cellID: cellID) {
            do {
                let lease = try await manager.acquireLease(
                    cellID: cellID,
                    nodeID: runtimeShadowNodeID,
                    leaseDurationTicks: runtimeShadowLeaseDurationTicks
                )
                if loadedInMemory {
                    _ = try await manager.touch(cellID: cellID, lease: lease)
                } else {
                    _ = try await manager.unloadFromMemory(cellID: cellID, lease: lease)
                }
            } catch {
                return
            }
            return
        }

        do {
            _ = try await manager.registerCell(
                cellID: cellID,
                policy: runtimePolicy,
                loadedInMemory: loadedInMemory,
                persistedSnapshotAvailable: cell.persistancy == .persistant,
                nodeID: runtimeShadowNodeID,
                leaseDurationTicks: runtimeShadowLeaseDurationTicks
            )
        } catch {
            return
        }
    }

    private func runtimeLifecyclePolicy(from policy: CellLifecyclePolicy) -> RuntimeLifecyclePolicy? {
        let memoryTTL = policy.memoryTTL ?? 0
        let persistedTTL = policy.persistedDataTTL
        if memoryTTL <= 0 && (persistedTTL ?? 0) <= 0 {
            return .nonExpiring
        }

        let hasMemoryTTL = memoryTTL > 0
        let memoryTicks: UInt64 = hasMemoryTTL
            ? max(1, UInt64(ceil(memoryTTL)))
            : (UInt64.max / 4)
        let warningTicks: UInt64 = hasMemoryTTL
            ? UInt64(ceil(max(0, policy.warningLeadTime)))
            : 0
        let persistedTicks: UInt64?
        if let persistedTTL, persistedTTL > 0 {
            persistedTicks = UInt64(ceil(persistedTTL))
        } else {
            persistedTicks = nil
        }

        let memoryExpiryAction: RuntimeMemoryExpiryAction
        switch policy.memoryExpiryAction {
        case .notifyOnly:
            memoryExpiryAction = .notifyOnly
        case .unloadFromMemory:
            memoryExpiryAction = .unload
        case .persistAndUnload:
            memoryExpiryAction = .persistAndUnload
        }
        return .expiring(
            memoryTTLTicks: memoryTicks,
            memoryWarningLeadTicks: warningTicks,
            persistedDataTTLTicks: persistedTicks,
            tombstoneGraceTicks: 0,
            memoryExpiryAction: memoryExpiryAction
        )
    }

    private func runtimeLifecycleNowTick() -> UInt64 {
        if let timeSource = runtimeShadowTimeSource {
            return timeSource.nowTick()
        }
        return 0
    }

    private func persistenceWriteOptions(for cell: Emit, fallbackOwnerIdentityUUID: String?) -> CellStorageWriteOptions {
        let ownerUUID = fallbackOwnerIdentityUUID ?? cell.agreementTemplate.owner.uuid
        let nowTick = runtimeLifecycleNowTick()
        let encryptedAtRestRequired: Bool
        if let resolution = try? cell.agreementTemplate.runtimeLifecycleResolution(nowTick: nowTick) {
            encryptedAtRestRequired = resolution.encryptedAtRestRequired
        } else {
            encryptedAtRestRequired = true
        }
        return CellStorageWriteOptions(
            ownerIdentityUUID: ownerUUID,
            encryptedAtRestRequired: encryptedAtRestRequired
        )
    }

    private func ensurePersistedCellMasterKeyLoaded() async {
        if CellBase.persistedCellMasterKey != nil {
            return
        }
        let secretTag = "cell.persistence.master.v1"

        if let scopedSecretProvider = CellBase.defaultScopedSecretProvider,
           let seedData = try? await scopedSecretProvider.scopedSecretData(tag: secretTag, minimumLength: 32) {
            CellBase.configurePersistedCellMasterKey(seedData: seedData)
            return
        }

        if let vaultSecretProvider = CellBase.defaultIdentityVault as? ScopedSecretProviderProtocol,
           let seedData = try? await vaultSecretProvider.scopedSecretData(tag: secretTag, minimumLength: 32) {
            CellBase.configurePersistedCellMasterKey(seedData: seedData)
            return
        }

        guard let identityVault = CellBase.defaultIdentityVault else {
            return
        }
        if let tuple = try? await identityVault.aquireKeyForTag(tag: secretTag) {
            let seedData = Data("\(tuple.key).\(tuple.iv)".utf8)
            CellBase.configurePersistedCellMasterKey(seedData: seedData)
        }
    }

    private func syncRuntimeShadowUnloadIfNeeded(uuid: String, persistedSnapshotAvailable: Bool) async {
        guard runtimeShadowEnabled else {
            return
        }
        guard let manager = runtimeShadowManager else {
            return
        }
        let cellID = RuntimeCellID(uuid)
        guard await manager.readState(cellID: cellID) != nil else {
            return
        }
        do {
            let lease = try await manager.acquireLease(
                cellID: cellID,
                nodeID: runtimeShadowNodeID,
                leaseDurationTicks: runtimeShadowLeaseDurationTicks
            )
            if persistedSnapshotAvailable {
                _ = try await manager.applyWarningCommand(
                    cellID: cellID,
                    lease: lease,
                    command: .persistAndUnload
                )
            } else {
                _ = try await manager.unloadFromMemory(cellID: cellID, lease: lease)
            }
        } catch {
            return
        }
    }

    private func syncRuntimeShadowDeleteIfNeeded(uuid: String) async {
        guard runtimeShadowEnabled else {
            return
        }
        guard let manager = runtimeShadowManager else {
            return
        }
        let cellID = RuntimeCellID(uuid)
        guard await manager.readState(cellID: cellID) != nil else {
            return
        }
        do {
            let lease = try await manager.acquireLease(
                cellID: cellID,
                nodeID: runtimeShadowNodeID,
                leaseDurationTicks: runtimeShadowLeaseDurationTicks
            )
            _ = try await manager.applyWarningCommand(
                cellID: cellID,
                lease: lease,
                command: .delete
            )
        } catch {
            return
        }
    }

    private func typeNameFromRuntime(_ type: Any.Type) -> String {
        String(String(describing: type).split(separator: ".").last ?? "err")
    }
    
    public func loadCell(from cellConfiguration: CellConfiguration, into sourceCellClient: Absorb, requester: Identity ) async throws -> [Emit] {
        
//        print("Auditor state1: \(await auditor.auditorState())")
        let facilitator = CellClusterFacilitator()
        let configurationName = cellConfiguration.name
        withStateLock {
            loadCellFacilitators[configurationName] = facilitator
        }
        defer {
            withStateLock {
                loadCellFacilitators[configurationName] = nil
            }
        }
        
        if let references = cellConfiguration.cellReferences {
            // Fase 1: start oppkoblingen mot alle eksterne referanser samtidig.
            // Rundturen — WebSocket-oppkobling, handshake, proxy-representasjon —
            // er uavhengig per endepunkt og er det som dominerer lastetiden. En
            // flate med N eksterne referanser betalte tidligere summen av N
            // rundturer; nå betaler den den lengste.
            let prefetched = prefetchRemoteReferenceCells(references, requester: requester)
            defer {
                // Ingen oppkobling skal overleve at lastingen avbrytes eller feiler.
                for task in prefetched.values { task.cancel() }
            }

            // Fase 2: koble dem inn i deklarert rekkefølge. Dette leddet muterer
            // den delte source-cellen, og setKeysAndValues er sist-vinner, så
            // rekkefølgen bærer semantikk og skal fortsatt være sekvensiell.
            for currentReference in references {
                try await loadCell(
                    from: currentReference,
                    into: sourceCellClient,
                    using: facilitator,
                    requester: requester,
                    preresolved: prefetched[Self.prefetchKey(for: currentReference.endpoint)]
                )
            }
        }
//        print("Auditor state2   : \(await auditor.auditorState())")
        return await facilitator.all
    }
   
    // MARK: - Parallell oppkobling av referanser

    /// Endepunkter som koster en nettverksrundtur. Lokale celler resolveres
    /// i prosessen og har ingenting å overlappe; de holdes utenfor også fordi
    /// den lokale resolvestien rører delt resolver-tilstand som ikke er ment
    /// for samtidighet.
    static func isRemoteReferenceEndpoint(_ endpoint: String) -> Bool {
        guard let components = URLComponents(string: endpoint.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased() else {
            return false
        }
        if scheme == "ws" || scheme == "wss" {
            return true
        }
        guard scheme == "cell",
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              host.isEmpty == false,
              host.lowercased() != "localhost" else {
            return false
        }
        return true
    }

    static func prefetchKey(for endpoint: String) -> String {
        endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Settes for å tvinge den gamle sekvensielle stien. Finnes for måling og
    /// som nødbrems hvis en vert ikke tåler samtidige oppkoblinger.
    static var sequentialReferenceLoadingForced: Bool {
        let raw = ProcessInfo.processInfo.environment["CELLPROTOCOL_SEQUENTIAL_REFERENCE_LOAD"] ?? ""
        return ["1", "true", "yes"].contains(raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }

    /// Starter oppkoblingen mot hvert distinkte eksterne endepunkt med én gang.
    /// Feiler én, avbrytes ikke de andre — feilen bæres videre og kastes først
    /// når fase 2 kommer til den referansen, slik at feilrekkefølgen og
    /// detach-oppførselen er nøyaktig som før.
    private func prefetchRemoteReferenceCells(
        _ references: [CellReference],
        requester: Identity
    ) -> [String: Task<Emit, Error>] {
        guard Self.sequentialReferenceLoadingForced == false else { return [:] }

        var tasks = [String: Task<Emit, Error>]()
        for reference in references {
            let endpoint = Self.prefetchKey(for: reference.endpoint)
            guard Self.isRemoteReferenceEndpoint(endpoint), tasks[endpoint] == nil else { continue }
            tasks[endpoint] = Task { [weak self] in
                guard let self else { throw CellResolverError.bridgeSetupError }
                return try await self.cellAtEndpoint(endpoint: endpoint, requester: requester)
            }
        }
        if tasks.count > 1 {
            CellBase.diagnosticLog(
                "reference_prefetch_started count=\(tasks.count)",
                domain: .resolver
            )
        }
        return tasks
    }

    func identity(for requester: Identity?, or identityDomain: String) async -> Identity {
        if requester == nil {
            if let tmpIdentity = await CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: true) {
                return tmpIdentity
            }
        }
        return requester!
    }
    
    func loadCell(
        from reference: CellReference,
        into source: Absorb,
        using facilitator: CellClusterFacilitator,
        requester: Identity,
        preresolved: Task<Emit, Error>? = nil
    ) async throws {
        do {
            // En ferdigstartet oppkobling brukes som den er. Feilet den, kastes
            // den samme feilen her — vi prøver bevisst ikke på nytt, fordi en
            // retry uten aktiv infrastrukturfeil skjuler en deterministisk bug.
            let target: Emit
            if let preresolved {
                target = try await preresolved.value
            } else {
                target = try await self.cellAtEndpoint(endpoint: reference.endpoint, requester: requester)
            }
            CellBase.diagnosticLog("Loaded cell at endpoint \(reference.endpoint)", domain: .resolver)
            try await connectToLoadedCell(target: target, into: source, reference: reference, facilitator: facilitator, requester: requester)
        } catch {
            print("loadCell from reference failed with error: \(error) reference: \(reference)")
            source.detach(label: reference.label, requester: requester)
            throw error
        }
    }
    
    private func connectToLoadedCell(target: Emit, into source: Absorb, reference: CellReference, facilitator: CellClusterFacilitator,requester: Identity?) async throws  {
        let identity = await self.identity(for: requester, or: target.identityDomain)
        // Only try to connect if target is not already connected
        if await facilitator.loadConnectedCellEmitter(for: reference.id) == nil {
            let connectState = try await source.attach(emitter: target, label: reference.label, requester: identity)
            if connectState == .connected {
                // recursivly connect and subscribe if possible
                await facilitator.storeConnectedCellEmitter(publisher: target, for: reference.id)
                if reference.subscribeFeed {
                    try await source.absorbFlow(label: reference.label, requester: identity)
                    
                    // Should set value be sent after of before feed? hmmm...
                    try await lookupKeysAndValues(target: target, reference: reference, requester: identity)
                }
                // load subscriptions
                try await loadSubscriptions(target: target, reference: reference, facilitator: facilitator, requester: identity)
            } else {
                CellBase.diagnosticLog("Skipping subscription load because connectState=\(connectState)", domain: .resolver)
            }
        } else {
            CellBase.diagnosticLog("Target already connected; skipping duplicate load", domain: .resolver)
        }
    }
    
    private func lookupKeysAndValues(target: Emit, reference: CellReference, requester: Identity) async throws {
        CellBase.diagnosticLog("lookupKeysAndValues endpoint=\(reference.endpoint)", domain: .resolver)
        if let meddleTarget = target as? Meddle {
//            if let keysAndValues = reference.setKeysAndValues {
            var targetValue: ValueType?
                for currentKeyValue in reference.setKeysAndValues {
                    if let value = currentKeyValue.value {
                        CellBase.diagnosticLog("Setting key=\(currentKeyValue.key) with explicit value", domain: .resolver)
                        targetValue = try await meddleTarget.set(keypath: currentKeyValue.key, value: value, requester: requester)
                    } else {
                        CellBase.diagnosticLog("Fetching key=\(currentKeyValue.key) for assignment", domain: .resolver)
                        targetValue = try await meddleTarget.get(keypath: currentKeyValue.key, requester: requester)
                    }
                    if let target = currentKeyValue.target,
                       let targetValue {
                        if target.hasPrefix("cell://"),
                           let targetURL = URL(string: target)
                        {
                            _ = try await set(value: targetValue, into: targetURL, requester: requester)
                            
                        } else {
                            
                            _ = try await meddleTarget.set(keypath: target, value: targetValue, requester: requester)
                        }
                    }
                }
//            }
        }
    }

    // These methods may be elevated to become part of resolver protocol ...or another utility protocol??
    public func get(from url: URL, requester: Identity) async throws -> ValueType? {
        // cell://<host>/Purposes/state
        // cell://<host>/<cell endpoint>/<keypath>
        let (cellURL, keypath) = splitCellURL(cellURL: url)
        
        guard let keypath = keypath,
            let target = try await emitCellAtCellEndpoint(endpointUrl: cellURL, requester: requester) as? Meddle else {
            // throw something
            return nil
        }
        try await authorizeMeddleIfAvailable(
            target: target,
            keypath: keypath,
            method: .get,
            defaultAccess: "r---",
            requester: requester
        )
        let resultValue = try await target.get(keypath: keypath, requester: requester)
        
        CellBase.diagnosticLog(
            "Resolver get completed",
            domain: .resolver
        )
        
        return resultValue
    }
    
    public func set(value: ValueType, into url: URL, requester: Identity) async throws -> ValueType? {
        // cell:///Purposes/state
        CellBase.diagnosticLog(
            "Resolver set requested",
            domain: .resolver
        )
        let (cellURL, keypath) = splitCellURL(cellURL: url)
        
        guard let keypath = keypath,
              let target = try await emitCellAtCellEndpoint(endpointUrl: cellURL, requester: requester) as? Meddle else {
            // throw something
            return nil
        }
        try await authorizeMeddleIfAvailable(
            target: target,
            keypath: keypath,
            method: .set,
            defaultAccess: "-w--",
            requester: requester
        )
        let resultValue = try await target.set(keypath: keypath, value: value, requester: requester)
        CellBase.diagnosticLog(
            "Resolver set completed hasResult=\(resultValue != nil)",
            domain: .resolver
        )
        return resultValue
    }

    private func authorizeMeddleIfAvailable(
        target: Meddle,
        keypath: String,
        method: ExploreContractMethod,
        defaultAccess: String,
        requester: Identity
    ) async throws {
        if let runtimeReadyTarget = target as? CellRuntimeReady {
            try await runtimeReadyTarget.ensureRuntimeReady()
        }
        guard let authorizer = target as? CellAuthorizationDeciding else {
            return
        }
        let requestedAccess = try await MeddleOperationAuthorizationRequirementResolver.resolve(
            target: target,
            keypath: keypath,
            method: method,
            requester: requester
        ) ?? defaultAccess
        let decision = await authorizer.authorizationDecision(
            requestedAccess: requestedAccess,
            at: keypath,
            for: requester
        )
        CellBase.diagnosticLog(
            "Resolver authorization keypath=\(keypath) access=\(requestedAccess) allowed=\(decision.allowed) path=\(decision.path.rawValue)",
            domain: .resolver
        )
        if !decision.allowed {
            throw CellAuthorizationError.denied(decision)
        }
    }

    private func splitCellURL(cellURL: URL) -> (URL, String?) {
        var responseURL = cellURL
        var keypath: String?
        let pathArray = cellURL.pathComponents
        if pathArray.count > 1 {
            keypath = pathArray.last
            responseURL = cellURL.deletingLastPathComponent()
        }
        CellBase.diagnosticLog("Cell URL split hasKeypath=\(keypath != nil)", domain: .resolver)
        return (responseURL, keypath)
    }
    
    private func loadSubscriptions(target: Emit, reference: CellReference, facilitator: CellClusterFacilitator, requester: Identity ) async throws {
        if let targetClient = target as? Absorb /*, let subscriptions = reference.subscriptions */ {
            
            for currentReference in reference.subscriptions {
                CellBase.diagnosticLog(
                    "Loading subscription \(currentReference.endpoint) into \(targetClient.self)",
                    domain: .resolver
                )
                try await loadCell(from: currentReference, into: targetClient, using: facilitator, requester: requester)
            }
        }
    }
    
    func pushFlowElement(_ flowElement: FlowElement, into absorber: Absorb, requester: Identity) async {
        let pushCell = FlowElementPusherCell(owner: requester)
        do {
            let connectState = try await absorber.attach(emitter: pushCell, label: "push", requester: requester)
            if connectState == .connected {
                try await absorber.absorbFlow(label: "push", requester: requester)
                pushCell.feedPublisher.send(flowElement)
                pushCell.feedPublisher.send(completion: .finished)
            }
        } catch {
            pushCell.feedPublisher.send(completion: .failure(error))
        }
    }
    
    // This is probably the wrong way to do it... maybe just use the endpoint in a hashtable?
    func cellUUID(from endpointString: String) -> String {
        let pathComponents = endpointString.split(separator: "/")
        
        let uuid = pathComponents.last! as String.SubSequence
        
        
        return String(uuid)
    }
    
    
    public func cellAtEndpoint(endpoint: String, requester: Identity) async throws -> Emit {
        guard let endpointUrl = URL(string: endpoint) else {
            throw CellResolverError.failedToCreateUrlEndpoint(from: endpoint)
        }
        return try await emitCellAtEndpoint(
            endpointUrl: endpointUrl,
            endpoint: endpoint,
            requester: requester,
            requiredRemoteRoute: nil,
            requiredRemoteRouteGeneration: nil
        )
    }

    /// Opens one host-selected WebSocket endpoint with exact, process-local proof
    /// scopes, including known child Cells needed before description discovery.
    /// Supply these from trusted host policy, never from a remote configuration
    /// or signing challenge. An empty list denies every identity-origin scope.
    /// Ordinary lookups and lookups with different pins cannot reuse this bridge.
    public func cellAtEndpoint(
        endpoint: String,
        requester: Identity,
        identityProofScopes: [BridgeIdentityProofScope]
    ) async throws -> Emit {
        guard let url = URL(string: endpoint),
              url.scheme == "ws" || url.scheme == "wss" else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: endpoint)
        }
        return try await emitCellAtWSEndpoint(
            endpoint: endpoint, requester: requester, identityProofScopes: identityProofScopes
        )
    }

    /// Resolves a remote `cell://` endpoint through exactly the supplied host
    /// route. If another caller changes the host route before resolution
    /// completes, this operation fails instead of silently continuing through
    /// the replacement route.
    public func cellAtEndpoint(
        endpoint: String,
        requester: Identity,
        remoteRoute: RemoteCellHostRoute
    ) async throws -> Emit {
        guard let endpointUrl = URL(string: endpoint) else {
            throw CellResolverError.failedToCreateUrlEndpoint(from: endpoint)
        }
        guard endpointUrl.scheme?.lowercased() == "cell",
              let host = endpointUrl.host,
              !host.isEmpty,
              host.lowercased() != "localhost" else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: endpoint)
        }
        guard let routeGeneration = installRemoteCellHostRoute(host, route: remoteRoute) else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: endpoint)
        }
#if DEBUG
        if let hook = withStateLock({ remoteRouteInstalledHookForTesting }) {
            await hook(normalizedHostKey(host), routeGeneration)
        }
#endif
        return try await emitCellAtEndpoint(
            endpointUrl: endpointUrl,
            endpoint: endpoint,
            requester: requester,
            requiredRemoteRoute: remoteRoute,
            requiredRemoteRouteGeneration: routeGeneration
        )
    }
    
    public func emitCellAtEndpoint(endpointUrl: URL, endpoint:String, requester: Identity) async throws -> Emit {
        try await emitCellAtEndpoint(
            endpointUrl: endpointUrl,
            endpoint: endpoint,
            requester: requester,
            requiredRemoteRoute: nil,
            requiredRemoteRouteGeneration: nil
        )
    }

    private func emitCellAtEndpoint(
        endpointUrl: URL,
        endpoint: String,
        requester: Identity,
        requiredRemoteRoute: RemoteCellHostRoute?,
        requiredRemoteRouteGeneration: UInt64?
    ) async throws -> Emit {
        let emitCell: Emit
        switch endpointUrl.scheme {
        case "ws", "wss":
            guard requiredRemoteRoute == nil else {
                throw CellResolverError.invalidRemoteCellReference(endpoint: endpoint)
            }
            emitCell = try await emitCellAtWSEndpoint(endpoint: endpoint, requester: requester) // TODO: Consider using only url
        case "cell":
            emitCell = try await emitCellAtCellEndpoint(
                endpointUrl: endpointUrl,
                requester: requester,
                requiredRemoteRoute: requiredRemoteRoute,
                requiredRemoteRouteGeneration: requiredRemoteRouteGeneration
            )
        default:
            throw CellResolverError.unsupportedUrlScheme
        }
        let preparedCell = try await prepareCellForRuntime(emitCell)
        if let requiredRemoteRoute,
           let requiredRemoteRouteGeneration,
           let host = endpointUrl.host,
           remoteCellHostRouteMatches(
               host: host,
               route: requiredRemoteRoute,
               generation: requiredRemoteRouteGeneration
           ) == false {
            throw RemoteCellBridgeRouteError.routeChanged
        }
        return preparedCell
    }
    
    private func emitCellAtWSEndpoint(
        endpoint: String,
        requester: Identity,
        identityProofScopes: [BridgeIdentityProofScope]? = nil
    ) async throws -> Emit {
        guard let endpointURL = URL(string: endpoint) else {
            throw TransportError.InvalidURL
        }
        if endpointURL.scheme == "ws" && !CellBase.allowsInsecureWebSocket(toHost: endpointURL.host) {
            throw CellResolverError.insecureWebSocketNotAllowed(endpoint: endpoint)
        }
        let principal = try await proveRemoteBridgePrincipal(
            requester,
            logicalEndpoint: endpoint
        )
        let emitCell = try await self.cellBridgeEmit(
            for: endpoint,
            principal: principal,
            identityProofScopes: identityProofScopes
        )
        await touchLifecycle(for: emitCell)
        return emitCell
        
//        
//        guard let identity = await CellBase.defaultIdentityVault?.identity(for: endpoint, makeNewIfNotFound: true) else {
//            throw CellResolverError.identityNotFound
//        }
////        let cloudBridgeSetup = try await self.setupCloudBridge(endpoint: endpoint, identity: identity)
//        let cloudBridgeSetup = try await self.cellBridgeEmit(for: endpoint, and: identity)
//        return cloudBridgeSetup
    }
    
    private func emitCellAtCellEndpoint(
        endpointUrl: URL,
        requester: Identity,
        requiredRemoteRoute: RemoteCellHostRoute? = nil,
        requiredRemoteRouteGeneration: UInt64? = nil
    ) async throws -> Emit {
        if let host = endpointUrl.host, host != "", host != "localhost" {
            return try await emitCellAtRemoteCellEndpoint(
                endpointUrl: endpointUrl,
                requester: requester,
                requiredRemoteRoute: requiredRemoteRoute,
                requiredRemoteRouteGeneration: requiredRemoteRouteGeneration
            )
        }
        guard requiredRemoteRoute == nil else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: endpointUrl.absoluteString)
        }
        
        var targetCellUUID = endpointUrl.path
        if targetCellUUID.hasPrefix("/") {
            targetCellUUID.remove(at: targetCellUUID.startIndex)
        }
        let emitCell = try await emitCellWithReference(reference: targetCellUUID, identity: requester)
        await touchLifecycle(for: emitCell)
        return emitCell
    }

    private func emitCellAtRemoteCellEndpoint(
        endpointUrl: URL,
        requester: Identity,
        requiredRemoteRoute: RemoteCellHostRoute? = nil,
        requiredRemoteRouteGeneration: UInt64? = nil,
        pinnedIdentityProofScopes: [BridgeIdentityProofScope]? = nil,
        applyOwnedCompanionPolicy: Bool = true
    ) async throws -> Emit {
        try Task.checkCancellation()
        if applyOwnedCompanionPolicy, pinnedIdentityProofScopes == nil,
           let scopes = try await ownedCompanionProofScopes(
               for: endpointUrl, requester: requester,
               requiredRemoteRoute: requiredRemoteRoute,
               requiredRemoteRouteGeneration: requiredRemoteRouteGeneration) {
            return try await emitCellAtRemoteCellEndpoint(
                endpointUrl: endpointUrl, requester: requester,
                requiredRemoteRoute: requiredRemoteRoute,
                requiredRemoteRouteGeneration: requiredRemoteRouteGeneration,
                pinnedIdentityProofScopes: scopes, applyOwnedCompanionPolicy: false)
        }
        let logicalEndpoint = endpointUrl.absoluteString
        let principal = try await proveRemoteBridgePrincipal(
            requester,
            logicalEndpoint: logicalEndpoint
        )
        try Task.checkCancellation()
        while true {
            try Task.checkCancellation()
            let routeSnapshot = try remoteCellHostRouteSnapshot(
                for: endpointUrl,
                requiring: requiredRemoteRoute,
                generation: requiredRemoteRouteGeneration
            )
            let unpinnedCacheKey = remoteCellBridgeCacheKey(
                endpoint: logicalEndpoint,
                principal: principal,
                routeSnapshot: routeSnapshot
            )
            // Pins are part of the bridge's identity, as for pinned WebSocket lookups.
            let cacheKey = pinnedIdentityProofScopes.map { pins in
                unpinnedCacheKey + "|pinned-identity-proof-v1|" + Set(pins).map {
                    cacheKeyComponent(cacheKeyComponent($0.domain) + cacheKeyComponent($0.resource))
                }.sorted().joined(separator: "|")
            } ?? unpinnedCacheKey

            if let cachedBridge = withStateLock({ remoteCellBridgeCache[cacheKey]?.emit }),
               let cachedBase = cachedBridge as? BridgeBase,
               cachedBase.hasAuthenticatedChannel, !cachedBase.isRetired {
                try Task.checkCancellation()
                guard isCurrentRemoteCellHostRoute(routeSnapshot) else {
                    if requiredRemoteRoute != nil {
                        throw RemoteCellBridgeRouteError.routeChanged
                    }
                    continue
                }
                await touchLifecycle(for: cachedBridge)
                return cachedBridge
            }

            guard let pending = try withStateLock({ () throws -> PendingRemoteCellBridgeTask? in
                guard remoteCellHostRoutes[routeSnapshot.host] == routeSnapshot.route,
                      remoteCellHostRouteGenerations[routeSnapshot.host] == routeSnapshot.generation else {
                    return nil
                }
                if let existingTask = pendingRemoteCellBridgeTasks[cacheKey] {
                    return existingTask
                }

                guard canAdmitBridgeKey(cacheKey) else { throw CellResolverError.bridgeSetupError }
                let id = UUID()
                let task = Task<Emit, Error> { [weak self] in
                    guard let self else {
                        throw CellResolverError.bridgeSetupError
                    }
                    return try await self.makeCurrentRemoteCellBridgeEmit(
                        for: endpointUrl,
                        logicalEndpoint: logicalEndpoint,
                        principal: principal,
                        routeSnapshot: routeSnapshot,
                        pinnedIdentityProofScopes: pinnedIdentityProofScopes
                    )
                }
                let pending = PendingRemoteCellBridgeTask(
                    id: id,
                    task: task,
                    host: routeSnapshot.host
                )
                pendingRemoteCellBridgeTasks[cacheKey] = pending
                return pending
            }) else {
                if requiredRemoteRoute != nil {
                    throw RemoteCellBridgeRouteError.routeChanged
                }
                continue
            }

            do {
                let bridge = try await pending.task.value
                let entry = RemoteCellBridgeCacheEntry(
                    emit: bridge,
                    requester: principal.requester,
                    host: routeSnapshot.host
                )
                let published = withStateLock { () -> Bool in
                    if pendingRemoteCellBridgeTasks[cacheKey]?.id == pending.id {
                        pendingRemoteCellBridgeTasks[cacheKey] = nil
                    }
                    guard remoteCellHostRoutes[routeSnapshot.host] == routeSnapshot.route,
                          remoteCellHostRouteGenerations[routeSnapshot.host] == routeSnapshot.generation,
                          (bridge as? BridgeBase)?.isRetired != true else {
                        retainRetiringBridge(bridge, key: cacheKey)
                        return false
                    }
                    remoteCellBridgeCache[cacheKey] = entry
                    return true
                }
                guard published else {
                    retireRemoteCellBridge(entry)
                    await (bridge as? BridgeBase)?.finishRetirement()
                    try Task.checkCancellation()
                    if requiredRemoteRoute != nil {
                        throw RemoteCellBridgeRouteError.routeChanged
                    }
                    continue
                }
                // Publishing or retiring the shared task result must happen before
                // observing waiter-local cancellation. Otherwise a cancelled waiter
                // can orphan a successfully opened bridge and remove the singleflight
                // entry before another waiter can consume it.
                try Task.checkCancellation()
                await touchLifecycle(for: bridge)
                return bridge
            } catch {
                withStateLock {
                    if pendingRemoteCellBridgeTasks[cacheKey]?.id == pending.id {
                        pendingRemoteCellBridgeTasks[cacheKey] = nil
                    }
                }
                if Task.isCancelled {
                    throw CancellationError()
                }
                if isCurrentRemoteCellHostRoute(routeSnapshot) == false {
                    if requiredRemoteRoute != nil {
                        throw RemoteCellBridgeRouteError.routeChanged
                    }
                    continue
                }
                throw error
            }
        }
    }

    /// Resolves the requester's own named Cell and its declared companions on
    /// the host, checks that each is owned by the requester's key, and returns
    /// their concrete Cells (and the caller's own names in the described domain)
    /// as the exact proof scopes. nil when no policy covers this endpoint.
    private func ownedCompanionProofScopes(
        for endpointUrl: URL,
        requester: Identity,
        requiredRemoteRoute: RemoteCellHostRoute?,
        requiredRemoteRouteGeneration: UInt64?
    ) async throws -> [BridgeIdentityProofScope]? {
        guard let host = endpointUrl.host else { return nil }
        let publisher = trimmedSlashes(endpointUrl.path)
        guard let companions = withStateLock({ () -> [String]? in
            let key = normalizedHostKey(host)
            guard remoteOwnedCellDomains[key] != nil else { return nil }
            return remoteOwnedCompanionCells[key]?[publisher]
        }) else { return nil }
        var scopes: [BridgeIdentityProofScope] = []
        for name in [publisher] + companions {
            guard var components = URLComponents(url: endpointUrl, resolvingAgainstBaseURL: false) else {
                throw CellResolverError.invalidRemoteCellReference(endpoint: endpointUrl.absoluteString)
            }
            components.path = "/" + name
            guard let probeURL = components.url else {
                throw CellResolverError.invalidRemoteCellReference(endpoint: endpointUrl.absoluteString)
            }
            let probe = try await emitCellAtRemoteCellEndpoint(
                endpointUrl: probeURL, requester: requester,
                requiredRemoteRoute: requiredRemoteRoute,
                requiredRemoteRouteGeneration: requiredRemoteRouteGeneration,
                applyOwnedCompanionPolicy: false)
            // Check the target itself, not only its kind: the description must
            // name the requester's own signing key as owner of that concrete Cell.
            // Static code for which operand failed; no identity, domain or Cell ID is logged.
            let trusted = remoteOwnNamedRequestScope(host: host, name: name)
            let target = (probe as? BridgeBase)?.describedProofTarget
            let refusal: String? = trusted == nil ? "policy_missing"
                : target == nil ? "description_missing"
                : target?.scope.domain != trusted?.describedDomain ? "description_domain_not_trusted"
                : target?.owner == nil ? "description_owner_missing"
                : target?.owner?.referencesSameSigningIdentity(as: requester) != true ? "description_owner_key_mismatch"
                : UUID(uuidString: target?.scope.resource ?? "") == nil ? "described_cell_not_concrete"
                : nil
            guard refusal == nil, let trusted, let target else {
                CellBase.diagnosticLog("Owned companion lookup refused code=\(refusal ?? "unknown") step=\(name == publisher ? "publisher" : "companion")", domain: .bridge)
                throw RemoteOwnedCompanionError.notRequestersOwnCell(name)
            }
            scopes.append(target.scope)
            scopes.append(trusted.request)
        }
        return scopes
    }

    private func makeCurrentRemoteCellBridgeEmit(
        for endpointUrl: URL,
        logicalEndpoint: String,
        principal: ProvenRemoteBridgePrincipal,
        routeSnapshot: RemoteCellHostRouteSnapshot,
        pinnedIdentityProofScopes: [BridgeIdentityProofScope]? = nil
    ) async throws -> Emit {
        try Task.checkCancellation()
        let bridge = try await makeRemoteCellBridgeEmit(
            for: endpointUrl,
            logicalEndpoint: logicalEndpoint,
            principal: principal,
            routeSnapshot: routeSnapshot,
            pinnedIdentityProofScopes: pinnedIdentityProofScopes
        )
        do {
            try Task.checkCancellation()
            guard isCurrentRemoteCellHostRoute(routeSnapshot) else {
                throw RemoteCellBridgeRouteError.routeChanged
            }
            // Remote proxies are principal-bound and therefore must not enter
            // the resolver's process-global named-cell registry.
            return bridge
        } catch {
            if isCurrentRemoteCellHostRoute(routeSnapshot) == false,
               routeSnapshot.route.connectionSharing == .multiplexedV2 {
                remoteBridgeConnectionPool.reset(
                    host: routeSnapshot.host,
                    routeGeneration: routeSnapshot.generation
                )
            }
            retireRemoteCellBridge(
                RemoteCellBridgeCacheEntry(
                    emit: bridge,
                    requester: principal.requester,
                    host: routeSnapshot.host
                )
            )
            await (bridge as? BridgeBase)?.finishRetirement()
            throw error
        }
    }

    private func remoteCellHostRouteSnapshot(
        for endpointURL: URL,
        requiring requiredRoute: RemoteCellHostRoute? = nil,
        generation requiredGeneration: UInt64? = nil
    ) throws -> RemoteCellHostRouteSnapshot {
        guard let host = endpointURL.host else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: endpointURL.absoluteString)
        }
        let normalizedHost = normalizedHostKey(host)
        guard let routeState = withStateLock({ () -> (RemoteCellHostRoute, UInt64)? in
            guard let route = remoteCellHostRoutes[normalizedHost] else { return nil }
            return (route, remoteCellHostRouteGenerations[normalizedHost] ?? 0)
        }) else {
            throw CellResolverError.missingRemoteCellHostRegistration(host: host)
        }
        guard (requiredRoute == nil || requiredRoute == routeState.0),
              (requiredGeneration == nil || requiredGeneration == routeState.1) else {
            throw RemoteCellBridgeRouteError.routeChanged
        }
        return RemoteCellHostRouteSnapshot(
            host: normalizedHost,
            route: routeState.0,
            generation: routeState.1
        )
    }

    private func remoteCellHostRouteMatches(
        host: String,
        route: RemoteCellHostRoute,
        generation: UInt64
    ) -> Bool {
        let normalizedHost = normalizedHostKey(host)
        return withStateLock {
            remoteCellHostRoutes[normalizedHost] == route
                && remoteCellHostRouteGenerations[normalizedHost] == generation
        }
    }

    private func isCurrentRemoteCellHostRoute(_ snapshot: RemoteCellHostRouteSnapshot) -> Bool {
        withStateLock {
            remoteCellHostRoutes[snapshot.host] == snapshot.route
                && remoteCellHostRouteGenerations[snapshot.host] == snapshot.generation
        }
    }

    /// A `cell://host:443/…` reference must name the same audience as `cell://host/…`.
    /// BridgeChannelAuthentication.Endpoint rejects an explicit default port
    /// (wss:443, ws:80) so every audience has one spelling; drop it here.
    static func nonDefaultWebSocketPort(_ port: Int?, scheme: String) -> Int? {
        switch (scheme, port) {
        case ("wss", 443?), ("ws", 80?): return nil
        default: return port
        }
    }

    private func remoteWebSocketEndpoint(from cellEndpointURL: URL) throws -> String {
        guard let host = cellEndpointURL.host else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: cellEndpointURL.absoluteString)
        }
        let normalizedHost = normalizedHostKey(host)
        guard let route = withStateLock({ remoteCellHostRoutes[normalizedHost] }) else {
            throw CellResolverError.missingRemoteCellHostRegistration(host: host)
        }

        let resolvedScheme: String
        switch route.schemePreference {
        case .automatic:
            resolvedScheme = allowsAutomaticInsecureWebSocket(for: host) ? "ws" : "wss"
        case .ws:
            resolvedScheme = "ws"
        case .wss:
            resolvedScheme = "wss"
        }

        if resolvedScheme == "ws" && !CellBase.allowsInsecureWebSocket(toHost: host) {
            throw CellResolverError.insecureWebSocketNotAllowed(endpoint: cellEndpointURL.absoluteString)
        }

        let cellPath = trimmedSlashes(cellEndpointURL.path)
        guard !cellPath.isEmpty else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: cellEndpointURL.absoluteString)
        }

        let routePath = trimmedSlashes(route.websocketEndpoint)
        let websocketPath = routePath.isEmpty ? "/\(cellPath)" : "/\(routePath)/\(cellPath)"

        var components = URLComponents()
        components.scheme = resolvedScheme
        components.host = host
        components.port = Self.nonDefaultWebSocketPort(cellEndpointURL.port, scheme: resolvedScheme)
        components.path = websocketPath
        if let queryItemsProvider = CellBase.remoteWebSocketQueryItemsProvider {
            let queryItems = queryItemsProvider(cellEndpointURL).filter { item in
                item.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            }
            if queryItems.isEmpty == false {
                components.queryItems = queryItems
            }
        }

        guard let websocketURL = components.url else {
            throw CellResolverError.failedToCreateUrlEndpoint(from: cellEndpointURL.absoluteString)
        }
        return websocketURL.absoluteString
    }

    private func remoteWebSocketConnectionURL(
        from cellEndpointURL: URL,
        publisherUUID: String,
        route: RemoteCellHostRoute
    ) throws -> URL {
        guard let host = cellEndpointURL.host else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: cellEndpointURL.absoluteString)
        }

        let resolvedScheme = try remoteWebSocketScheme(
            for: route,
            host: host,
            endpoint: cellEndpointURL.absoluteString
        )

        let cellPath = trimmedSlashes(cellEndpointURL.path)
        guard !cellPath.isEmpty else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: cellEndpointURL.absoluteString)
        }

        let routePath = trimmedSlashes(route.websocketEndpoint)
        let orderedPathSuffix: String
        switch route.pathLayout {
        case .endpointThenPublisherUUID:
            orderedPathSuffix = "\(cellPath)/\(publisherUUID)"
        case .publisherUUIDThenEndpoint:
            orderedPathSuffix = "\(publisherUUID)/\(cellPath)"
        }

        let websocketPath = routePath.isEmpty
            ? "/\(orderedPathSuffix)"
            : "/\(routePath)/\(orderedPathSuffix)"

        var components = URLComponents()
        components.scheme = resolvedScheme
        components.host = host
        components.port = Self.nonDefaultWebSocketPort(cellEndpointURL.port, scheme: resolvedScheme)
        components.path = websocketPath

        guard let websocketURL = components.url else {
            throw CellResolverError.failedToCreateUrlEndpoint(from: cellEndpointURL.absoluteString)
        }
        return websocketURL
    }

    private func remoteWebSocketScheme(
        for route: RemoteCellHostRoute,
        host: String,
        endpoint: String
    ) throws -> String {
        let resolvedScheme: String
        switch route.schemePreference {
        case .automatic:
            resolvedScheme = allowsAutomaticInsecureWebSocket(for: host) ? "ws" : "wss"
        case .ws:
            resolvedScheme = "ws"
        case .wss:
            resolvedScheme = "wss"
        }

        if resolvedScheme == "ws" && !CellBase.allowsInsecureWebSocket(toHost: host) {
            throw CellResolverError.insecureWebSocketNotAllowed(endpoint: endpoint)
        }
        return resolvedScheme
    }

    private func allowsAutomaticInsecureWebSocket(for host: String) -> Bool {
        guard CellBase.allowsInsecureWebSocket(toHost: host) else { return false }
        let normalizedHost = normalizedHostKey(host)
        return normalizedHost == "127.0.0.1"
            || normalizedHost == "::1"
            || normalizedHost == "[::1]"
            || normalizedHost == "localhost"
            || normalizedHost.hasSuffix(".local")
    }

    private func normalizedHostKey(_ host: String) -> String {
        host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    private func trimmedSlashes(_ value: String) -> String {
        value.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }
    
    /*
     name or uuid
     if name resolve to uuid - also check identity unique resolution
     check if it is a template
     check if uuid is loaded in memory
     if it is persistable
     */
    private func isUUID(_ uuidString: String) -> Bool {
        if let _ = UUID(uuidString: uuidString) {
            return true
        }
        return false
    }
    
    private func emitCellWithReference(reference: String, identity: Identity) async throws -> Emit {
        if isUUID(reference) {
            if let cell = await loadCellFromMemory(uuid:reference) {
                await adoptEntityUniqueScopeIfRegistered(cell)
                if cell.cellScope.isOwnerBound {
                    guard try await validatesIdentityUniqueDirectReferenceAccess(
                        cell,
                        requester: identity
                    ) else {
                        throw CellSetupError.ownerAuthorityUnavailable
                    }
                }
                if let endpoint = await auditor.cellname(for: cell.uuid),
                   let resolve = await auditor.loadNamedResolve(endpoint) {
                    await applyLifecycleTrackingIfNeeded(
                        cell: cell,
                        resolve: resolve,
                        endpoint: endpoint,
                        identity: identity
                    )
                }
                return cell
            }
            if let cell = try await loadCellFromPersistance(uuid: reference, requester: identity) {
                if let endpoint = await auditor.cellname(for: cell.uuid),
                   let resolve = await auditor.loadNamedResolve(endpoint) {
                    await applyLifecycleTrackingIfNeeded(
                        cell: cell,
                        resolve: resolve,
                        endpoint: endpoint,
                        identity: identity
                    )
                }
                return cell
            }
            print("Error cell not found for: \(reference) at emit cell with reference")
            throw CellResolverError.cellNotFound
        }

        let resolve = await auditor.loadNamedResolve(reference)
        switch resolve?.cellScope {
        case .template:
            let cell = try await createCell(reference: reference, requester: identity)
            await applyLifecycleTrackingIfNeeded(
                cell: cell,
                resolve: resolve,
                endpoint: reference,
                identity: identity
            )
            return cell
        case .scaffoldUnique:
            // The Cell's own `owner` is ground truth. The Identity the vault
            // returns for the resolve's domain says nothing about who owns an
            // existing Cell, so a difference is never a reason to drop, replace
            // or delete it. Access is decided by the Cell's own admission.
            let emitter: Emit
            if resolve?.cellPersistancy == .persistant {
                emitter = try await cellLoadingSequence(key: reference, loaders: [
                    loadCellFromMemory(name:),
                    loadStoredSharedCell(name:),
                    createAndRegisterCell(reference:)
                ])
            } else {
                // A transient shared Cell has no persistence contract. An
                // unrelated unavailable storage backend must therefore not
                // prevent recreation after lifecycle eviction.
                emitter = try await cellLoadingSequence(key: reference, loaders: [
                    loadCellFromMemory(name:),
                    createAndRegisterCell(reference:)
                ])
            }
            await applyLifecycleTrackingIfNeeded(
                cell: emitter,
                resolve: resolve,
                endpoint: reference,
                identity: identity
            )
            return emitter
        case .entityUnique:
            if let linked = try await emitLinkedEntityUniqueCell(reference: reference, resolve: resolve, identity: identity) {
                return linked
            }
            fallthrough
        case .identityUnique:
            if let existingUUID = await auditor.loadIdentityCellUuid(
                name: reference,
                identity: identity
            ) {
                // A named lookup is proven as the request itself (scaffold domain and
                // name), exactly as when the instance is first created.
                let namedRequest = resolve.map { BridgeIdentityProofScope(domain: $0.identityDomain, resource: reference) }
                if let cell = await auditor.loadIdentityCellInstance(
                    name: reference,
                    identity: identity
                ) {
                    switch try await validateIdentityUniqueOwner(cell, requester: identity, namedRequest: namedRequest) {
                    case .valid:
                        await applyLifecycleTrackingIfNeeded(
                            cell: cell,
                            resolve: resolve,
                            endpoint: reference,
                            identity: identity
                        )
                        return cell
                    case .mismatchedReference:
                        // A persistent mapping to a Cell owned by someone else is
                        // corrupt metadata. Refuse; never put a new Cell beside it.
                        if resolve?.cellPersistancy == .persistant {
                            CellBase.diagnosticLog(
                                "Refusing owner-bound endpoint=\(reference) identity=\(identity.uuid): mapped live cell \(existingUUID) has another owner",
                                domain: .resolver
                            )
                            throw CellSetupError.ownerAuthorityUnavailable
                        }
                        await auditor.unregisterIdentityReference(
                            uuid: existingUUID,
                            name: reference,
                            identity: identity
                        )
                    case .authorityUnproven:
                        throw CellSetupError.ownerAuthorityUnavailable
                    }
                }
                if await auditor.loadIdentityCellUuid(name: reference, identity: identity) != nil {
                    do {
                        let cell = try await loadPersonalCellFromPersistance(
                            name: reference,
                            identity: identity,
                            namedRequest: namedRequest
                        )
                        await applyLifecycleTrackingIfNeeded(
                            cell: cell,
                            resolve: resolve,
                            endpoint: reference,
                            identity: identity
                        )
                        return cell
                    } catch let failure as PersonalCellPersistenceLoadError
                                where failure == .missing || failure == .ownerReferenceMismatch {
                        // The resolver knows this identity has a stored Cell here.
                        // A missing file or a file owned by someone else is an
                        // error to report, not a reason to start over with an
                        // empty Cell. Only a non-persistent resolve may recreate.
                        if resolve?.cellPersistancy == .persistant {
                            CellBase.diagnosticLog(
                                "Refusing owner-bound endpoint=\(reference) identity=\(identity.uuid): stored cell \(existingUUID) is \(failure == .missing ? "missing" : "owned by another identity")",
                                domain: .resolver
                            )
                            throw failure == .missing
                                ? CellSetupError.persistedCellUnavailable
                                : CellSetupError.ownerAuthorityUnavailable
                        }
                        await auditor.unregisterIdentityReference(
                            uuid: existingUUID,
                            name: reference,
                            identity: identity
                        )
                    } catch {
                        throw error
                    }
                }
            }
            let cell = try await createAndRegisterPersonalCell(endpoint: reference, identity: identity)
            await applyLifecycleTrackingIfNeeded(
                cell: cell,
                resolve: resolve,
                endpoint: reference,
                identity: identity
            )
            return cell
        case .none:
            if await auditor.loadIdentityCellUuid(name: reference, identity: identity) != nil {
                if let cell = await auditor.loadIdentityCellInstance(name: reference, identity: identity) {
                    guard case .valid = try await validateIdentityUniqueOwner(cell, requester: identity) else {
                        throw CellSetupError.ownerAuthorityUnavailable
                    }
                    return cell
                }
                do {
                    return try await loadPersonalCellFromPersistance(
                        name: reference,
                        identity: identity
                    )
                } catch {
                    // Scope is unknown here, so even a missing persistence
                    // record is not authority to mutate identity metadata.
                    throw error
                }
            }
            
            return try await cellLoadingSequence(key: reference, loaders: [
                    loadCellFromMemory(uuid:),
                    loadCellFromMemory(name:),
                    loadCellFromPersistance(uuid:),
                    loadCellFromPersistance(name:)
                ])
        }
    }

    // Should this be refactored?
    func cellLoadingSequence(key: String, loaders: [(String) async throws -> Emit?]) async throws -> Emit {
        for loader in loaders {
            if let cell = try await loader(key) {
                return cell
            }
        }
        print("Did NOT find any EmitCell with name: \(key)!!!")
        throw CellResolverError.cellNotFound
    }

    private func loadCellFromMemory(name: String) async -> Emit? {
        await auditor.loadCellInstance(forEndpoint: name)
    }
    private func loadCellFromMemory(uuid: String) async -> Emit? {
        await auditor.loadCellInstance(forUUID: uuid)
    }
    private func loadCellFromPersistance(uuid: String) async throws -> Emit? {
        try await loadTypedEmitCell(with: uuid)
    }

    private func loadCellFromPersistance(uuid: String, requester: Identity) async throws -> Emit? {
        try await loadTypedEmitCell(with: uuid, requester: requester)
    }
    /// Reads a Cell from storage and returns the one live instance of it, or nil
    /// when nothing is stored. `requireAccess` must decide on the Cell it is
    /// given: it is asked about the decoded Cell before anything is installed on
    /// it, and about the live one when another load came first.
    private func loadLiveCell(
        uuid: String,
        endpoint: String? = nil,
        unavailable: Error = CellSetupError.persistedCellUnavailable,
        requireAccess: (Emit) async throws -> Void
    ) async throws -> Emit? {
        while true {
            let load = await auditor.beginLoad(uuid: uuid)
            do {
                let decoded: Emit
                switch await loadTypedEmitCellResult(with: uuid) {
                case .loaded(let loaded):
                    decoded = loaded
                case .missing:
                    await auditor.endLoad(load)
                    return nil
                case .unavailable:
                    throw unavailable
                }
                try await requireAccess(decoded)
                _ = try await prepareCellForRuntime(decoded)
                let registered = try await auditor.registerLoadedReference(decoded, endpoint: endpoint, load: load)
                await auditor.endLoad(load)
                // Nil: the Cell was live, stored and unloaded meanwhile. Read the newer data.
                guard let live = registered else { continue }
                if live !== decoded {
                    // The live Cell's members may have changed since this one was read.
                    try await requireAccess(live)
                }
                return live
            } catch {
                await auditor.endLoad(load)
                throw error
            }
        }
    }

    private func loadPersonalCellFromPersistance(name: String, identity: Identity,
                                                 namedRequest: BridgeIdentityProofScope? = nil) async throws -> Emit {
        guard let uuid = await auditor.loadIdentityCellUuid(name: name, identity: identity),
              tcUtility != nil || CellBase.typedCellUtility != nil else {
            throw PersonalCellPersistenceLoadError.unavailable
        }
        // A persisted identity-unique mapping is metadata, not proof that
        // the active requester owns the decoded Cell. The stored signing
        // identity is validated before runtime readiness, because readiness may
        // restore resolver mappings or install other process-wide state.
        let cell = try await loadLiveCell(uuid: uuid, unavailable: PersonalCellPersistenceLoadError.unavailable) { cell in
            switch try await validateIdentityUniqueOwner(cell, requester: identity, namedRequest: namedRequest) {
            case .valid:
                break
            case .mismatchedReference:
                throw PersonalCellPersistenceLoadError.ownerReferenceMismatch
            case .authorityUnproven:
                CellBase.diagnosticLog(
                    "Refusing persisted identity-unique cell without owner key proof endpoint=\(name) cell=\(uuid)",
                    domain: .resolver
                )
                throw CellSetupError.ownerAuthorityUnavailable
            }
        }
        guard let cell else { throw PersonalCellPersistenceLoadError.missing }
        await lifecycleTracker.touchPersistedCell(uuid: uuid)
        return cell
    }
    /// Nil only when the name has never had a Cell. A name whose Cell is missing
    /// is an error: a new, empty Cell beside it would hide the loss.
    private func loadStoredSharedCell(name: String) async throws -> Emit? {
        guard let uuid = await auditor.celluuid(for: name) else { return nil }
        if let cell = try await loadTypedEmitCell(with: name) {
            return cell
        }
        CellBase.diagnosticLog(
            "Refusing shared endpoint=\(name): its stored cell \(uuid) is missing",
            domain: .resolver
        )
        throw CellSetupError.persistedCellUnavailable
    }

    private func loadCellFromPersistance(name: String) async throws -> Emit? {
        try await loadTypedEmitCell(with: name)
    }
    

    private func createCell(reference: String, requester: Identity) async throws -> Emit {
        guard let resolve = await auditor.loadNamedResolve(reference) else {
            print("Error cell not found for: \(reference) at create cell")
            throw CellResolverError.cellNotFound
        }
        await ensurePersistedCellMasterKeyLoaded()
        let instance = try await resolve.new(requester: requester)
        
        guard let emitCell = instance as? Emit else {
            print("Error cell not found for: \(reference) at create cell(2)")
            throw CellResolverError.cellNotFound
        }
        _ = try await prepareCellForRuntime(emitCell)
        try await auditor.registerReference(emitCell)
        return emitCell
    }
    
    private func createAndRegisterCell(reference: String) async throws -> Emit? {
        guard let resolve = await auditor.loadNamedResolve(reference) else {
            print("Error cell not found for: \(reference) at create and register cell")
            throw CellResolverError.cellNotFound
        }
        let durable = resolve.cellPersistancy == .persistant
        if durable, await auditor.sharedRegisterAllowsNewCells() == false {
            // Without the register the resolver cannot know that this name never
            // had a Cell, so it must not create one.
            throw CellSetupError.persistedCellUnavailable
        }
        await ensurePersistedCellMasterKeyLoaded()
        let instance = try await resolve.new(requester: resolve.ownerForNewSharedCell())
        guard let cell = instance as? Emit else {
            print("Error cell not found for: \(reference) at create and register cell(2)")
            throw CellResolverError.cellNotFound
        }
        cell.cellScope = resolve.cellScope
        cell.persistancy = resolve.cellPersistancy
        _ = try await prepareCellForRuntime(cell)

        // Creating a shared Cell is one operation: data on disk, name on disk,
        // then visible. A failure at any step fails the whole resolve.
        let written = durable ? try await storeNewSharedCell(cell) : false
        do {
            try await auditor.registerNewSharedCell(cell, name: reference, stored: written)
        } catch {
            // Only this call has seen `cell`; undoing it loses nothing.
            if written {
                _ = deletePersistedCellData(uuid: cell.uuid)
                await lifecycleTracker.untrackPersistedCell(uuid: cell.uuid)
            }
            switch error {
            case ResolverAuditor.AuditorError.registerAtAlreadyTakenEndpoint,
                 ResolverAuditor.AuditorError.nameHeldByStoredCell:
                // A concurrent first resolve of this name won. Both requesters
                // share the winner.
                if let winner = await loadCellFromMemory(name: reference) { return winner }
                return try await loadStoredSharedCell(name: reference)
            default:
                CellBase.diagnosticLog("Shared cell register write failed endpoint=\(reference): \(error)", domain: .resolver)
                throw CellSetupError.persistedCellUnavailable
            }
        }

        var flowElement = FlowElement(title: "Resolver event", content: .string("registered_named_cell"), properties: FlowElement.Properties(type: .event, contentType: .string))
        flowElement.topic = "register"
        if let resolverEmitter = withStateLock({ self.resolverEmitter })
        {
             resolverEmitter.pushFlowElement(flowElement, requester: resolverEmitter.owner)
        }
        return cell
    }

    /// Writes a shared Cell and reports failure. Returns false for a Cell that
    /// cannot be stored at all (not `Codable`, or no storage configured).
    private func storeNewSharedCell(_ cell: Emit) async throws -> Bool {
        guard let tcUtility = self.tcUtility, let codableEmit = cell as? Codable else { return false }
        await ensurePersistedCellMasterKeyLoaded()
        do {
            try tcUtility.storeAsTypedCellChecked(
                cellName: typeNameFromRuntime(Swift.type(of: cell)),
                cell: codableEmit,
                uuid: cell.uuid,
                options: persistenceWriteOptions(for: cell, fallbackOwnerIdentityUUID: nil)
            )
        } catch {
            throw CellSetupError.persistedCellUnavailable
        }
        await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
        return true
    }

    private func createAndRegisterPersonalCell(endpoint: String, identity: Identity) async throws -> Emit {
        guard let resolve = await auditor.loadNamedResolve(endpoint) else {
            print("Error cell not found for: \(endpoint) at create and register personal cell")
            throw CellResolverError.cellNotFound
        }
        guard await requesterProvesSigningControl(identity, domain: resolve.identityDomain, resource: endpoint) else {
            throw CellSetupError.ownerAuthorityUnavailable
        }
        let durable = resolve.cellPersistancy == .persistant
        if durable, await auditor.durableRegisterIsWritable() == false {
            // The register of stored owner-bound Cells could not be read. A new
            // Cell now could stand beside one we have lost track of.
            throw CellSetupError.persistedCellUnavailable
        }
        await ensurePersistedCellMasterKeyLoaded()
        let instance = try await resolve.new(requester: identity)
        guard let cell = instance as? Emit else {
            print("Error cell not found for: \(endpoint) at create and register personal cell (2)")
            throw CellResolverError.cellNotFound
        }
        cell.cellScope = resolve.cellScope
        cell.persistancy = resolve.cellPersistancy
        _ = try await prepareCellForRuntime(cell)

        // A persistent Cell is written before anyone can be told it exists, and
        // a failed write fails the resolve. The mapping is only recorded once
        // the Cell is on disk, so a stored mapping always has a stored Cell.
        var written = false
        if durable, let tcUtility = self.tcUtility, let codableEmit = cell as? Codable {
            let typeName = String(String(describing: instance.self).split(separator: ".").last ?? "err")
            do {
                try tcUtility.storeAsTypedCellChecked(
                    cellName: typeName,
                    cell: codableEmit,
                    uuid: cell.uuid,
                    options: persistenceWriteOptions(
                        for: cell,
                        fallbackOwnerIdentityUUID: identity.uuid
                    )
                )
            } catch {
                throw CellSetupError.persistedCellUnavailable
            }
            written = true
            await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
        }

        do {
            try await auditor.registerPersonalReference(cell, endpoint: endpoint, identity: identity)
        } catch ResolverAuditor.AuditorError.registerAtAlreadyTakenEndpoint {
            if written { _ = deletePersistedCellData(uuid: cell.uuid) }
            guard let registered = await auditor.loadIdentityCellInstance(
                name: endpoint,
                identity: identity
            ), case .valid = try await validateIdentityUniqueOwner(
                registered,
                requester: identity
            ) else {
                throw CellSetupError.ownerAuthorityUnavailable
            }
            return registered
        }
        if written {
            do {
                try await auditor.recordDurablePersonalReference(
                    cellUUID: cell.uuid,
                    name: endpoint,
                    identityUUID: identity.uuid
                )
            } catch {
                CellBase.diagnosticLog(
                    "Owner-bound cell register write failed endpoint=\(endpoint) identity=\(identity.uuid): \(error)",
                    domain: .resolver
                )
                await auditor.unregisterIdentityReference(uuid: cell.uuid, name: endpoint, identity: identity)
                _ = deletePersistedCellData(uuid: cell.uuid)
                throw CellSetupError.persistedCellUnavailable
            }
        }
        // Push notification for updated personal cell register
        var flowElement = FlowElement(title: "Resolver event", content: .string("registered_identity_named_cell"), properties: FlowElement.Properties(type: .event, contentType: .string))
        flowElement.topic = "register"
        if let resolverEmitter = withStateLock({ self.resolverEmitter })
        {
             resolverEmitter.pushFlowElement(flowElement, requester: resolverEmitter.owner)
        }
        return cell
    }
    
    
    public func registerTransport(_ transportType: BridgeTransportProtocol.Type, for scheme: String) async throws {
        
        withStateLock {
            transports[scheme] = transportType
        }
    }
    
    
    
    func transportForScheme(_ scheme: String) throws -> BridgeTransportProtocol {
        guard let transportType = withStateLock({ self.transports[scheme] }) else {
            throw TransportError.TransportNotFound
        }
        let transport =  transportType.new()
        return transport
    }
    
    private func cellBridgeEmit(
        for endpoint: String,
        principal: ProvenRemoteBridgePrincipal,
        identityProofScopes: [BridgeIdentityProofScope]? = nil
    ) async throws -> Emit {
        var cacheKey = legacyBridgeCacheKey(endpoint: endpoint, principal: principal)
        if let identityProofScopes {
            // Pin policy is part of both cache and in-flight identity. Keep nil
            // (discovery) distinct from [] (explicit deny), and compare sets.
            let scopes = Set(identityProofScopes).map {
                cacheKeyComponent($0.domain) + cacheKeyComponent($0.resource)
            }.sorted()
            cacheKey += "|pinned-identity-proof-v1|" + scopes.map(cacheKeyComponent).joined(separator: "|")
        }

        if let cachedBridge = withStateLock({ remoteBridgeCache[cacheKey] }),
           let cachedBase = cachedBridge as? BridgeBase,
           cachedBase.hasAuthenticatedChannel, !cachedBase.isRetired {
            return cachedBridge
        }
        let pending = try withStateLock { () throws -> (UUID, Task<Emit, Error>) in
            if let task = pendingRemoteBridgeTasks[cacheKey], let token = pendingRemoteBridgeTokens[cacheKey] {
                return (token, task)
            }
            guard canAdmitBridgeKey(cacheKey) else { throw CellResolverError.bridgeSetupError }
            let token = UUID()
            let task = Task<Emit, Error> { [weak self] in
                guard let self else {
                    throw CellResolverError.bridgeSetupError
                }
                return try await self.makeCellBridgeEmit(
                    for: endpoint,
                    and: principal.requester,
                    identityProofScopes: identityProofScopes
                )
            }
            pendingRemoteBridgeTokens[cacheKey] = token
            pendingRemoteBridgeTasks[cacheKey] = task
            return (token, task)
        }
        do {
            let bridge = try await pending.1.value
            try withStateLock {
                // A late waiter on A cannot erase a newer singleflight B.
                if pendingRemoteBridgeTokens[cacheKey] == pending.0 {
                    pendingRemoteBridgeTasks[cacheKey] = nil
                    pendingRemoteBridgeTokens[cacheKey] = nil
                    guard (bridge as? BridgeBase)?.isRetired != true else {
                        retainRetiringBridge(bridge, key: cacheKey)
                        throw CellResolverError.bridgeSetupError
                    }
                    remoteBridgeCache[cacheKey] = bridge
                }
            }
            guard (bridge as? BridgeBase)?.isRetired != true else { throw CellResolverError.bridgeSetupError }
            return bridge
        } catch {
            withStateLock {
                if pendingRemoteBridgeTokens[cacheKey] == pending.0 {
                    pendingRemoteBridgeTasks[cacheKey] = nil
                    pendingRemoteBridgeTokens[cacheKey] = nil
                }
            }
            throw error
        }
    }

    private func makeCellBridgeEmit(
        for endpoint: String,
        and identity: Identity,
        identityProofScopes: [BridgeIdentityProofScope]? = nil
    ) async throws -> Emit {
        guard var endpointUrl = URL(string: endpoint) else {
            throw TransportError.InvalidURL
        }
        guard let transportScheme = endpointUrl.scheme else {
            throw TransportError.UnrecognisedScheme
        }
        
        
        let physicalTransport = try transportForScheme(transportScheme)
        let bridgeID = UUID().uuidString
        endpointUrl.appendPathComponent(bridgeID)
        let transport = try BridgeChannelTransport(underlying: physicalTransport,
            endpoint: .init(url: endpointUrl, domain: "bridge",
                allowInsecureLoopback: CellBase.allowsInsecureChannelLoopback))
        // TODO: Consider refactoring 
        let bridgeConfig = BridgeBase.Config(owner: identity, contractTemplate: await Agreement(), uuid: bridgeID, transport: transport, connection: .outbound, identityProofScopes: identityProofScopes)
        let cellBridge = try await BridgeBase(bridgeConfig)
        // Main already appended the bridge UUID before building the channel endpoint.
        return try await setupResolverBridge(cellBridge, transport: transport, endpoint: endpointUrl, diagnosticEndpoint: endpoint, identity: identity)
    }

    private func setupResolverBridge(_ bridge: BridgeBase, transport: BridgeTransportProtocol,
                                     endpoint: URL, diagnosticEndpoint: String, identity: Identity) async throws -> Emit {
        do {
            try await bridge.setTransport(transport, connection: .outbound)
            try await transport.setup(endpoint, identity: identity)
            try Task.checkCancellation()
            do {
                try await bridge.retrieveProxyRepresentation(for: identity)
            } catch {
                // Protected cells can require admission before description.
                try Task.checkCancellation()
                CellBase.diagnosticLog("bridge_description_deferred:\(diagnosticEndpoint):\(error)", domain: .flow)
            }
            try Task.checkCancellation()
            return bridge
        } catch {
            bridge.beginRetirement()
            await bridge.finishRetirement()
            throw error
        }
    }

    private func makeRemoteCellBridgeEmit(
        for endpointUrl: URL,
        logicalEndpoint: String,
        principal: ProvenRemoteBridgePrincipal,
        routeSnapshot: RemoteCellHostRouteSnapshot,
        pinnedIdentityProofScopes: [BridgeIdentityProofScope]? = nil
    ) async throws -> Emit {
        guard let host = endpointUrl.host else {
            throw CellResolverError.invalidRemoteCellReference(endpoint: logicalEndpoint)
        }
        let route = routeSnapshot.route
        let identity = principal.requester
        let transportScheme = try remoteWebSocketScheme(
            for: route,
            host: host,
            endpoint: logicalEndpoint
        )
        let cellBridgeUUID = UUID().uuidString
        let transport: BridgeTransportProtocol
        let finalizedConnectionURL: URL

        switch route.connectionSharing {
        case .dedicated:
            let physicalTransport = try transportForScheme(transportScheme)
            finalizedConnectionURL = try remoteWebSocketConnectionURL(
                from: endpointUrl,
                publisherUUID: cellBridgeUUID,
                route: route
            )
            transport = try BridgeChannelTransport(underlying: physicalTransport,
                endpoint: .init(url: finalizedConnectionURL, domain: "bridge",
                    allowInsecureLoopback: CellBase.allowsInsecureChannelLoopback))
        case .multiplexedV2:
            guard let transportType = withStateLock({ transports[transportScheme] }) else {
                throw TransportError.TransportNotFound
            }
            finalizedConnectionURL = try remoteMultiplexSessionURL(
                from: endpointUrl,
                route: route
            )
            let key = BridgeConnectionPoolKey(
                sessionEndpoint: finalizedConnectionURL,
                identityUUID: principal.identityUUID,
                signingKeyFingerprint: principal.signingKeyFingerprint,
                homeVaultReference: principal.homeVaultReference,
                routeGeneration: routeSnapshot.generation
            )
            transport = try remoteBridgeConnectionPool.channelTransport(
                for: key,
                targetEndpoint: trimmedSlashes(endpointUrl.path),
                physicalTransportFactory: {
                    try BridgeChannelTransport(underlying: transportType.new(),
                        endpoint: .init(url: finalizedConnectionURL, domain: "bridge",
                            allowInsecureLoopback: CellBase.allowsInsecureChannelLoopback))
                }
            )
        }
        let ownNamedRequest = remoteOwnNamedRequestScope(host: endpointUrl.host, name: trimmedSlashes(endpointUrl.path))
        let bridgeConfig = BridgeBase.Config(
            owner: identity,
            contractTemplate: await Agreement(),
            uuid: cellBridgeUUID,
            transport: transport,
            connection: .outbound,
            identityProofScopes: pinnedIdentityProofScopes,
            // Only for names in trusted host policy; see BridgeIdentityProofAuthorization.
            identityProofOwnNamedRequest: ownNamedRequest?.request,
            identityProofDescribedDomain: ownNamedRequest?.describedDomain
        )
        let cellBridge = try await BridgeBase(bridgeConfig)
        return try await setupResolverBridge(cellBridge, transport: transport, endpoint: finalizedConnectionURL, diagnosticEndpoint: logicalEndpoint, identity: identity)
    }

    private func remoteMultiplexSessionURL(
        from cellEndpointURL: URL,
        route: RemoteCellHostRoute
    ) throws -> URL {
        guard let host = cellEndpointURL.host else {
            throw CellResolverError.invalidRemoteCellReference(
                endpoint: cellEndpointURL.absoluteString
            )
        }
        let resolvedScheme = try remoteWebSocketScheme(
            for: route,
            host: host,
            endpoint: cellEndpointURL.absoluteString
        )
        let routePath = trimmedSlashes(route.websocketEndpoint)
        let sessionPath = routePath.isEmpty ? "/session" : "/\(routePath)/session"

        var components = URLComponents()
        components.scheme = resolvedScheme
        components.host = host
        components.port = Self.nonDefaultWebSocketPort(cellEndpointURL.port, scheme: resolvedScheme)
        components.path = sessionPath
        if let queryItemsProvider = CellBase.remoteWebSocketQueryItemsProvider {
            let queryItems = queryItemsProvider(cellEndpointURL).filter {
                !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
            components.queryItems = queryItems.isEmpty ? nil : queryItems
        }
        guard let url = components.url else {
            throw CellResolverError.failedToCreateUrlEndpoint(
                from: cellEndpointURL.absoluteString
            )
        }
        return url
    }

    private func legacyBridgeCacheKey(
        endpoint: String,
        principal: ProvenRemoteBridgePrincipal
    ) -> String {
        [
            "remote-websocket-v1",
            endpoint,
            principal.identityUUID,
            principal.signingKeyFingerprint,
            principal.homeVaultReference
        ]
        .map(cacheKeyComponent)
        .joined(separator: "|")
    }

    private func remoteCellBridgeCacheKey(
        endpoint: String,
        principal: ProvenRemoteBridgePrincipal,
        routeSnapshot: RemoteCellHostRouteSnapshot
    ) -> String {
        return [
            "remote-cell-v1",
            endpoint,
            routeSnapshot.host,
            principal.identityUUID,
            principal.signingKeyFingerprint,
            principal.homeVaultReference,
            String(routeSnapshot.generation)
        ]
        .map(cacheKeyComponent)
        .joined(separator: "|")
    }

    private func proveRemoteBridgePrincipal(
        _ requester: Identity,
        logicalEndpoint: String
    ) async throws -> ProvenRemoteBridgePrincipal {
        let ownedRequester = Identity(
            requester.uuid,
            displayName: requester.displayName,
            identityVault: requester.identityVault
        )
        ownedRequester.publicSecureKey = requester.publicSecureKey
        ownedRequester.publicKeyAgreementSecureKey = requester.publicKeyAgreementSecureKey
        ownedRequester.homeVaultReference = requester.homeVaultReference
        ownedRequester.bridgeConnectHolder = requester.bridgeConnectHolder
        let provedControl = await IdentitySigningChallenge.proveControl(
            of: ownedRequester,
            domain: "cellprotocol.remote-bridge",
            resource: Self.remoteBridgeAuthorityChallengeResource(for: logicalEndpoint),
            action: "resolve",
            audience: "CellResolver"
        )
        guard provedControl,
              let signingKeyFingerprint = ownedRequester.signingPublicKeyFingerprint,
              signingKeyFingerprint.isEmpty == false,
              let homeVaultReference = ownedRequester.homeVaultReference,
              homeVaultReference.isEmpty == false else {
            throw CellSetupError.ownerAuthorityUnavailable
        }
        return ProvenRemoteBridgePrincipal(
            identityUUID: ownedRequester.uuid.lowercased(),
            signingKeyFingerprint: signingKeyFingerprint,
            homeVaultReference: homeVaultReference,
            requester: ownedRequester
        )
    }

    private func cacheKeyComponent(_ value: String) -> String {
        "\(value.utf8.count):\(value)"
    }

    private func retireRemoteCellBridge(_ entry: RemoteCellBridgeCacheEntry) {
        entry.emit.close(requester: entry.requester)
    }

    private func evictRemoteBridges(for uuid: String) {
        let normalizedUUID = uuid.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalizedUUID.isEmpty else { return }
        let retired = withStateLock { () -> [Emit] in
            let legacy = remoteBridgeCache.filter { $0.value.uuid.lowercased() == normalizedUUID }
            let remote = remoteCellBridgeCache.filter { $0.value.emit.uuid.lowercased() == normalizedUUID }
            for (key, emit) in legacy { retainRetiringBridge(emit, key: key); remoteBridgeCache[key] = nil }
            for (key, entry) in remote { retainRetiringBridge(entry.emit, key: key); remoteCellBridgeCache[key] = nil }
            return Array(legacy.values) + remote.values.map { $0.emit }
        }
        // Never join here: unregister can itself be called from an owned send.
        for emit in retired { (emit as? BridgeBase)?.beginRetirement() }
    }
    
    public func addCellResolve<T>(
        name: String,
        cellScope: CellUsageScope = .template,
        persistency: Persistancy = .ephemeral,
        identityDomain: String = "scaffold",
        lifecyclePolicy: CellLifecyclePolicy? = nil,
        type: T.Type
    ) async throws where T : Emit & OwnerInstantiable {
        let resolve = try await CellResolve(
            name: name,
            cellType: type,
            cellScope: cellScope,
            percistancy: persistency,
            lifecyclePolicy: lifecyclePolicy,
            identityDomain: identityDomain,
            resolver: self
        )
        try await auditor.storeNamedResolve(resolve: resolve)
        
        if persistency == .persistant {
            if let codableType = type as? Codable.Type {
                guard let tcUtility = tcUtility else {
                    throw CellSetupError.missingPersistanceUtility
                }
                
                try tcUtility.register(
                    name: String(describing: type.self),
                    type: codableType)
            }
        }
    }

    /// Does nothing. A resolve no longer stores an owner: the Identity for its
    /// domain is looked up in the current vault when a shared Cell is created,
    /// and an existing Cell keeps the owner it has. Remove the call.
    @available(*, deprecated, message: "Resolves hold no owner. Remove the call; existing Cells keep their own owner.")
    public func refreshNamedResolveOwnersFromCurrentVault() async {}
    
    public func registerNamedEmitCell(name: String, emitCell: Emit, scope: CellUsageScope = .scaffoldUnique /*, persistancy: Persistancy = .ephemeral */, identity: Identity) async throws {
        if scope.isOwnerBound {
            guard case .valid = try await validateIdentityUniqueOwner(
                emitCell,
                requester: identity
            ) else {
                throw CellSetupError.ownerAuthorityUnavailable
            }
        }
        _ = try await prepareCellForRuntime(emitCell)
        switch scope {
        case .template:
            try await auditor.registerReference(emitCell, endpoint: name)
            
        case .scaffoldUnique:
            do {
                if let resolve = await auditor.loadNamedResolve(name),
                   resolve.cellScope == .scaffoldUnique,
                   resolve.cellPersistancy == .persistant,
                   await auditor.celluuid(for: name) == nil {
                    // The host made the Cell itself. The name still must not
                    // exist without stored data.
                    guard await auditor.sharedRegisterAllowsNewCells() else {
                        throw CellSetupError.persistedCellUnavailable
                    }
                    emitCell.cellScope = resolve.cellScope
                    emitCell.persistancy = resolve.cellPersistancy
                    let stored = try await storeNewSharedCell(emitCell)
                    try await auditor.registerNewSharedCell(emitCell, name: name, stored: stored)
                } else {
                    try await auditor.registerReference(emitCell, endpoint: name)
                }
            } catch let error as CellSetupError {
                throw error
            } catch let error as ResolverAuditor.DurableRegisterError {
                CellBase.diagnosticLog("Shared cell register write failed endpoint=\(name): \(error)", domain: .resolver)
                throw CellSetupError.persistedCellUnavailable
            } catch ResolverAuditor.AuditorError.nameHeldByStoredCell {
                CellBase.diagnosticLog(
                    "Refusing to register \(emitCell.uuid) as \(name): another stored Cell has that name",
                    domain: .resolver
                )
                throw CellSetupError.persistedCellUnavailable
            } catch {
                // Legacy contract: a live Cell already holds the name and keeps it.
            }

        case .identityUnique, .entityUnique:
            try await auditor.registerPersonalReference(emitCell, endpoint: name, identity: identity)
        }
        let resolve = await auditor.loadNamedResolve(name)
        await applyLifecycleTrackingIfNeeded(
            cell: emitCell,
            resolve: resolve,
            endpoint: name,
            identity: identity
        )
//        if persistancy == .persistant {
//            
//        }
    }
    
    public func cellUUID(for name: String) async -> String? {
        
        return await auditor.celluuid(for: name)
    }
    
    public func namedCell(for uuid: String) async -> String? {
        return nil
    }
    
    public func unregisterEmitCell(uuid: String) async {
        evictRemoteBridges(for: uuid)
        await auditor.unregisterReference(uuid: uuid)
        await lifecycleTracker.untrackCell(uuid: uuid)
        await syncRuntimeShadowUnloadIfNeeded(uuid: uuid, persistedSnapshotAvailable: true)
    }

#if DEBUG
    @_spi(Testing)
    public func resetRuntimeStateForTesting() async {
        let retained = withStateLock {
            Array(remoteBridgeCache.values) + remoteCellBridgeCache.values.map { $0.emit }
                + retiringBridges.values.map { $0.emit }
        }
        retained.forEach { ($0 as? BridgeBase)?.beginRetirement() }
        let pendingTasks: [Task<Emit, Error>] = withStateLock {
            let tasks = Array(pendingRemoteBridgeTasks.values)
                + pendingRemoteCellBridgeTasks.values.map(\.task)
            namedCellResolves.removeAll(keepingCapacity: false)
            loadCellFacilitators.removeAll(keepingCapacity: false)
            entityAnchorLookupMisses.removeAll(keepingCapacity: false)
            resolverEmitter = nil
            scaffoldOwner = nil
            resolverEmittersByIdentityUUID.removeAll(keepingCapacity: false)
            remoteCellHostRoutes.removeAll(keepingCapacity: false)
            remoteCellHostRouteGenerations.removeAll(keepingCapacity: false)
            remoteCellBridgeCache.removeAll(keepingCapacity: false)
            pendingRemoteCellBridgeTasks.removeAll(keepingCapacity: false)
            remoteBridgeCache.removeAll(keepingCapacity: false)
            pendingRemoteBridgeTasks.removeAll(keepingCapacity: false)
            pendingRemoteBridgeTokens.removeAll(keepingCapacity: false)
            connectCellCancellables.removeAll(keepingCapacity: false)
            return tasks
        }
        pendingTasks.forEach { $0.cancel() }
        for task in pendingTasks {
            if let emit = try? await task.value {
                (emit as? BridgeBase)?.beginRetirement()
                await (emit as? BridgeBase)?.finishRetirement()
            }
        }
        for emit in retained { await (emit as? BridgeBase)?.finishRetirement() }
        withStateLock { retiringBridges = retiringBridges.filter { ($0.value.emit as? BridgeBase)?.isFullyRetired != true } }
        remoteBridgeConnectionPool.reset()
        await auditor.resetRuntimeStateForTesting()
        await lifecycleTracker.resetRuntimeStateForTesting()
    }
#endif

    public func loadTypedEmitCell(with reference: String) async throws -> Emit? {
        try await loadTypedEmitCell(with: reference, requester: nil)
    }

    public func loadTypedEmitCell(with reference: String, requester: Identity) async throws -> Emit? {
        try await loadTypedEmitCell(with: reference, requester: Optional(requester))
    }

    /// Loads persisted bytes only after restoring the process-local encryption
    /// key from the configured scoped secret provider. The tri-state result is
    /// retained so callers never replace an unreadable encrypted Cell as if it
    /// were missing.
    public func loadTypedEmitCellResult(with uuid: String) async -> TypedCellLoadResult {
        await ensurePersistedCellMasterKeyLoaded()
        guard let typedCellUtility = CellBase.typedCellUtility ?? tcUtility else {
            return .unavailable
        }
        return typedCellUtility.loadTypedEmitCellResult(with: uuid)
    }

    /// Restores one persistent scaffold-unique Cell from an owner-bound host
    /// manifest and atomically re-establishes its process-local name mapping.
    /// This is intentionally SPI-only: callers must already possess the
    /// trusted runtime-recovery capability and must preserve `missing`,
    /// `unavailable`, and `rejected` as distinct outcomes.
    @_spi(CellRuntimeRecovery)
    public func restorePersistedNamedScaffoldCell<T>(
        uuid: String,
        named endpoint: String,
        as expectedType: T.Type,
        requester: Identity,
        authorization: CellResolverRecoveryAuthorization
    ) async -> PersistedNamedScaffoldCellRestoreResult where T: Emit & OwnerInstantiable {
        _ = authorization
        guard let requestedUUID = UUID(uuidString: uuid) else {
            return .rejected(.invalidUUID)
        }
        let normalizedEndpoint = endpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard normalizedEndpoint == endpoint,
              normalizedEndpoint.isEmpty == false,
              normalizedEndpoint.contains("/") == false else {
            return .rejected(.invalidEndpoint)
        }
        guard let resolve = await auditor.loadNamedResolve(endpoint) else {
            return .rejected(.missingResolve)
        }
        guard resolve.cellScope == .scaffoldUnique else {
            return .rejected(.resolveScopeMismatch)
        }
        guard resolve.cellPersistancy == .persistant else {
            return .rejected(.resolvePersistenceMismatch)
        }
        guard ObjectIdentifier(resolve.cellType) == ObjectIdentifier(expectedType) else {
            return .rejected(.resolveTypeMismatch)
        }

        let emitCell: Emit
        switch await loadTypedEmitCellResult(with: uuid) {
        case .loaded(let loaded):
            emitCell = loaded
        case .missing:
            return .missing
        case .unavailable:
            return .unavailable
        }
        guard let persistedUUID = UUID(uuidString: emitCell.uuid),
              persistedUUID == requestedUUID else {
            return .rejected(.persistedUUIDMismatch)
        }
        guard emitCell.cellScope == .scaffoldUnique else {
            return .rejected(.persistedScopeMismatch)
        }
        guard emitCell.persistancy == .persistant else {
            return .rejected(.persistedPersistenceMismatch)
        }
        guard ObjectIdentifier(Swift.type(of: emitCell)) == ObjectIdentifier(expectedType) else {
            return .rejected(.persistedTypeMismatch)
        }
        guard await auditor.canRegisterPersistedNamedReference(
            uuid: emitCell.uuid,
            endpoint: endpoint
        ) else {
            return .rejected(.endpointConflict)
        }
        do {
            switch try await validateIdentityUniqueOwner(emitCell, requester: requester) {
            case .valid:
                break
            case .mismatchedReference:
                return .rejected(.ownerMismatch)
            case .authorityUnproven:
                return .rejected(.ownerAuthorityUnavailable)
            }
        } catch {
            return .rejected(.ownerAuthorityUnavailable)
        }
        do {
            _ = try await prepareCellForRuntime(emitCell)
        } catch {
            return .rejected(.runtimePreparationFailed)
        }
        do {
            try await auditor.registerPersistedNamedReference(emitCell, endpoint: endpoint)
        } catch {
            return .rejected(.endpointConflict)
        }
        await applyLifecycleTrackingIfNeeded(
            cell: emitCell,
            resolve: resolve,
            endpoint: endpoint,
            identity: requester
        )
        await lifecycleTracker.touchPersistedCell(uuid: emitCell.uuid)
        return .restored(emitCell)
    }

    private func loadTypedEmitCell(with reference: String, requester: Identity?) async throws -> Emit? {
        guard let uuid = isUUID(reference) ? reference : await auditor.celluuid(for: reference) else {
            return nil
        }
        // A UUID is an address, not a name: it must not enter the name table.
        let loaded = try await loadLiveCell(uuid: uuid, endpoint: isUUID(reference) ? nil : reference) { cell in
            await adoptEntityUniqueScopeIfRegistered(cell)
            guard cell.cellScope.isOwnerBound else { return }
            guard let requester else {
                throw CellSetupError.ownerAuthorityUnavailable
            }
            if isUUID(reference) {
                guard try await validatesIdentityUniqueDirectReferenceAccess(
                    cell,
                    requester: requester
                ) else {
                    throw CellSetupError.ownerAuthorityUnavailable
                }
            } else {
                guard case .valid = try await validateIdentityUniqueOwner(
                    cell,
                    requester: requester
                ) else {
                    throw CellSetupError.ownerAuthorityUnavailable
                }
            }
        }
        guard let loaded else { return nil }
        let endpoint = isUUID(reference) ? await auditor.cellname(for: uuid) : reference
        if let endpoint,
           let policy = (await auditor.loadNamedResolve(endpoint))?.lifecyclePolicy,
           let persistedTTL = policy.persistedDataTTL,
           persistedTTL > 0 {
            await lifecycleTracker.setPersistedTTL(
                uuid: uuid,
                ttl: persistedTTL,
                expiryAction: policy.persistedDataExpiryAction
            )
        }
        await lifecycleTracker.touchPersistedCell(uuid: uuid)
        return loaded
    }

    /// `namedRequest` is set only for a lookup by name in this scaffold's own
    /// registered domain. A requester reaching us over a bridge then proves the
    /// request itself, as on first creation, instead of a concrete Cell it cannot
    /// yet know: its bridge only answers for its own named request before the
    /// description. The key check is unchanged: a fresh nonce, verified against
    /// the key whose fingerprint equals the stored owner's.
    private func validateIdentityUniqueOwner(
        _ emitCell: Emit,
        requester: Identity,
        namedRequest: BridgeIdentityProofScope? = nil
    ) async throws -> IdentityUniqueOwnerValidation {
        let storedOwner = try await emitCell.getOwner(requester: requester)
        guard storedOwner.uuid == requester.uuid else {
            return .mismatchedReference
        }
        guard let storedFingerprint = storedOwner.signingPublicKeyFingerprint else {
            return identityUniqueOwnerAuthorityUnproven(
                .storedSigningFingerprintMissing,
                for: emitCell
            )
        }
        guard storedFingerprint == requester.signingPublicKeyFingerprint else {
            return identityUniqueOwnerAuthorityUnproven(
                .signingFingerprintMismatch,
                for: emitCell
            )
        }
        if let generalCell = emitCell as? GeneralCell {
            if let namedRequest, requester.identityVault is BridgeIdentityVault {
                guard await requesterProvesSigningControl(
                    requester, domain: namedRequest.domain, resource: namedRequest.resource
                ) else {
                    return identityUniqueOwnerAuthorityUnproven(.requesterSigningControlFailed, for: emitCell)
                }
                return generalCell.bindStoredOwnerAfterNamedRequestProof(requester)
                    ? .valid
                    : identityUniqueOwnerAuthorityUnproven(.runtimeOwnerBindingFailed, for: emitCell)
            }
            return await generalCell.bindStoredOwnerToRuntimeIdentity(requester)
                ? .valid
                : identityUniqueOwnerAuthorityUnproven(
                    .runtimeOwnerBindingFailed,
                    for: emitCell
                )
        }
        return await requesterProvesSigningControl(requester, domain: emitCell.identityDomain, resource: emitCell.uuid)
            ? .valid
            : identityUniqueOwnerAuthorityUnproven(
                .requesterSigningControlFailed,
                for: emitCell
            )
    }

    private func identityUniqueOwnerAuthorityUnproven(
        _ failure: IdentityUniqueOwnerAuthorityFailure,
        for emitCell: Emit
    ) -> IdentityUniqueOwnerValidation {
        CellBase.diagnosticLog(
            "IdentityUnique owner validation failed reason=\(failure.rawValue) "
                + "cellType=\(String(reflecting: Swift.type(of: emitCell)))",
            domain: .resolver
        )
        return .authorityUnproven(failure)
    }

    /// A concrete UUID may be resolved by either its proven owner or a subject
    /// holding an active signed Contract in that Cell. Named identity-unique
    /// references remain owner-bound because resolving a name also selects an
    /// Identity-specific instance. Returning the concrete Cell does not grant
    /// keypath access; GeneralCell still evaluates the Contract for every GET
    /// and SET operation.
    private func validatesIdentityUniqueDirectReferenceAccess(
        _ emitCell: Emit,
        requester: Identity
    ) async throws -> Bool {
        if case .valid = try await validateIdentityUniqueOwner(
            emitCell,
            requester: requester
        ) {
            return true
        }
        if emitCell.cellScope == .entityUnique,
           await requesterIsVerifiedSameEntity(asOwnerOf: emitCell, requester: requester) {
            return true
        }
        guard let generalCell = emitCell as? GeneralCell else {
            return false
        }
        return await generalCell.hasVerifiedAuthorizationContract(for: requester)
    }

    // MARK: entityUnique (PDD identitet-og-entitet-retting AP 4.1)

    /// The identity whose personal references hold the entity's instance for
    /// `reference`: the requester itself, or the single owner it has a verified
    /// `same_entity` link to for `domain`. Links to more than one owner are
    /// ambiguous and fail closed (nil).
    ///
    /// After a restart no links are loaded. Before deciding that the requester
    /// is an entity of its own (and may get a new instance), the resolver loads
    /// the link records of every owner that holds an instance under this name,
    /// once per owner and process. Otherwise a linked agent asking by name
    /// would be handed a new, empty Cell instead of the entity's.
    private func entityUniqueKeyIdentity(for requester: Identity, reference: String, domain: String) async -> Identity? {
        var owners = await sameEntityOwners(of: requester, domain: domain)
        if owners.isEmpty,
           await auditor.loadIdentityCellUuid(name: reference, identity: requester) == nil {
            for candidate in await auditor.identityUUIDs(withPersonalReferenceNamed: reference)
            where candidate != requester.uuid {
                await ensureIdentityLinksLoaded(ownerUUID: candidate)
            }
            owners = await sameEntityOwners(of: requester, domain: domain)
        }
        switch owners.count {
        case 0: return requester
        case 1: return Identity(owners[0], displayName: "entity-owner", identityVault: nil)
        default:
            CellBase.diagnosticLog("entityUnique: requester linked to \(owners.count) owners; refused", domain: .resolver)
            return nil
        }
    }

    private func sameEntityOwners(of requester: Identity, domain: String) async -> [String] {
        await IdentityLinkRegistry.shared.sameEntityOwnerUUIDs(
            requesterUUID: requester.uuid,
            requesterSigningKey: requester.publicSecureKey?.compressedKey,
            domain: domain
        )
    }

    /// A link is evidence, checked again on every resolve: active `same_entity`
    /// link to the cell's stored owner for the cell's domain, and proof that the
    /// requester controls the linked key. Never used for identity-unique cells.
    private func requesterIsVerifiedSameEntity(asOwnerOf cell: Emit, requester: Identity) async -> Bool {
        guard cell.cellScope == .entityUnique,
              let owner = try? await cell.getOwner(requester: requester),
              owner.uuid != requester.uuid else {
            return false
        }
        await ensureIdentityLinksLoaded(ownerUUID: owner.uuid)
        guard await IdentityLinkRegistry.shared.sameEntityLink(
                ownerUUID: owner.uuid,
                requesterUUID: requester.uuid,
                requesterSigningKey: requester.publicSecureKey?.compressedKey,
                domain: cell.identityDomain
              ) != nil else {
            return false
        }
        return await requesterProvesSigningControl(requester, domain: cell.identityDomain, resource: cell.uuid)
    }

    /// Name the owner's EntityAnchor is registered under in CellScaffold and Binding.
    public static let entityAnchorReferenceName = "EntityAnchor"

    /// After a restart the link registry is empty until the owner's EntityAnchor is
    /// loaded, so a linked identity would be refused until the owner shows up. Load
    /// the owner's persisted anchor once to let it restore its own validated link
    /// records. Nothing is returned to the requester and no reference is registered;
    /// the anchor's stored owner must be the owner of the entity-unique cell.
    private func ensureIdentityLinksLoaded(ownerUUID: String) async {
        guard await IdentityLinkRegistry.shared.hasLoadedLinks(ownerUUID: ownerUUID) == false,
              withStateLock({ entityAnchorLookupMisses.contains(ownerUUID) }) == false else { return }
        let owner = Identity(ownerUUID, displayName: "entity-owner", identityVault: nil)
        let name = Self.entityAnchorReferenceName
        let anchor: Emit
        if let live = await auditor.loadIdentityCellInstance(name: name, identity: owner) {
            anchor = live
        } else if let uuid = await auditor.loadIdentityCellUuid(name: name, identity: owner),
                  case .loaded(let loaded) = await loadTypedEmitCellResult(with: uuid) {
            anchor = loaded
        } else {
            CellBase.diagnosticLog("entityUnique: no EntityAnchor for owner=\(ownerUUID); links not loaded", domain: .resolver)
            _ = withStateLock { entityAnchorLookupMisses.insert(ownerUUID) }
            return
        }
        guard (try? await anchor.getOwner(requester: owner))?.uuid == ownerUUID else { return }
        _ = try? await prepareCellForRuntime(anchor)
    }

    private func validatesEntityUniqueAccess(_ cell: Emit, requester: Identity) async throws -> Bool {
        if case .valid = try await validateIdentityUniqueOwner(cell, requester: requester) {
            return true
        }
        return await requesterIsVerifiedSameEntity(asOwnerOf: cell, requester: requester)
    }

    /// Cells persisted while their resolve was identity-unique keep that scope
    /// in their data. When the registered resolve for the instance's name is now
    /// entity-unique, the policy wins (one-way: entityUnique is never narrowed
    /// back, and nothing else is widened).
    private func adoptEntityUniqueScopeIfRegistered(_ cell: Emit) async {
        guard cell.cellScope == .identityUnique,
              let name = await auditor.personalCellName(for: cell.uuid),
              let resolve = await auditor.loadNamedResolve(name),
              resolve.cellScope == .entityUnique else {
            return
        }
        cell.cellScope = .entityUnique
    }

    /// Named resolve for a requester that is linked to the entity's owner. Opens
    /// only an instance the owner already has; a link never creates one.
    /// Returns nil when the requester is the entity's owner itself.
    private func emitLinkedEntityUniqueCell(reference: String, resolve: CellResolve?, identity: Identity) async throws -> Emit? {
        guard let domain = resolve?.identityDomain else { throw CellResolverError.cellNotFound }
        guard let key = await entityUniqueKeyIdentity(for: identity, reference: reference, domain: domain) else {
            throw CellSetupError.ownerAuthorityUnavailable
        }
        guard key.uuid != identity.uuid else { return nil }
        func requireAccess(to cell: Emit) async throws {
            if cell.cellScope == .identityUnique, resolve?.cellScope == .entityUnique {
                cell.cellScope = .entityUnique
            }
            guard try await validatesEntityUniqueAccess(cell, requester: identity) else {
                throw CellSetupError.ownerAuthorityUnavailable
            }
        }
        let cell: Emit
        if let live = await auditor.loadIdentityCellInstance(name: reference, identity: key) {
            try await requireAccess(to: live)
            _ = try await prepareCellForRuntime(live)
            try await auditor.registerPersonalReference(live, endpoint: reference, identity: key)
            cell = live
        } else if let uuid = await auditor.loadIdentityCellUuid(name: reference, identity: key) {
            guard let loaded = try await loadLiveCell(uuid: uuid, requireAccess: requireAccess) else {
                throw CellSetupError.persistedCellUnavailable
            }
            cell = loaded
        } else {
            throw CellResolverError.cellNotFound
        }
        await applyLifecycleTrackingIfNeeded(cell: cell, resolve: resolve, endpoint: reference, identity: identity)
        return cell
    }

    /// Use the same scoped identity-origin envelope as GeneralCell. Bridge
    /// vaults deliberately reject arbitrary signing data. Generate the nonce
    /// locally and verify against the public key, never a requester-vault verdict.
    private func requesterProvesSigningControl(
        _ requester: Identity,
        domain: String,
        resource: String
    ) async -> Bool {
        guard let vault = requester.identityVault,
              let nonce = randomData(count: 64) else {
            return false
        }
        do {
            let challenge = try IdentitySigningChallenge.signingData(
                for: requester,
                trustedIdentity: requester,
                domain: domain,
                resource: resource,
                action: "checkIdentityOrigin",
                audience: "GeneralCell",
                nonce: nonce
            )
            try IdentitySigningChallenge.validateSigningData(challenge, for: requester)
            let signature = try await vault.signMessageForIdentity(
                messageData: challenge,
                identity: requester
            )
            return IdentityPublicKeySignatureVerifier.verify(
                signature: signature,
                messageData: challenge,
                identity: requester
            )
        } catch {
            return false
        }
    }

    public func loadTypedEmitCell(by name: String) async throws -> Emit? {
        
        
        guard let uuid = await auditor.celluuid(for: name) else {
            return nil
        }
        let loaded = try await loadLiveCell(uuid: uuid, endpoint: name) { cell in
            if cell.cellScope.isOwnerBound {
                throw CellSetupError.ownerAuthorityUnavailable
            }
        }
        guard let loaded else { return nil }
        if let policy = (await auditor.loadNamedResolve(name))?.lifecyclePolicy,
           let persistedTTL = policy.persistedDataTTL,
           persistedTTL > 0 {
            await lifecycleTracker.setPersistedTTL(
                uuid: uuid,
                ttl: persistedTTL,
                expiryAction: policy.persistedDataExpiryAction
            )
        }
        await lifecycleTracker.touchPersistedCell(uuid: uuid)
        return loaded
    }

    private func prepareCellForRuntime(_ cell: Emit) async throws -> Emit {
        if let runtimeReadyCell = cell as? CellRuntimeReady {
            try await runtimeReadyCell.ensureRuntimeReady()
        }
        return cell
    }

    public func registerRemoteCellHost(_ host: String, route: RemoteCellHostRoute = RemoteCellHostRoute()) {
        _ = installRemoteCellHostRoute(host, route: route)
    }

    public enum RemoteOwnedCompanionError: Error, Equatable {
        case invalidPolicy
        /// A named Cell was not described, or is not owned by the requester's key.
        case notRequestersOwnCell(String)
    }

    /// Declares that the requester's own named `publisher` Cell on `host` reads
    /// the requester's own named `companions` there (for example its entity
    /// anchor), and that the host registers these Cells in `identityDomain`.
    ///
    /// Before any description, a bridge to one of these names proves only its
    /// own named request in that domain; the peer chooses neither. A
    /// `cell://host/publisher` lookup first resolves each name as the requester,
    /// requires every description to name that domain and the requester's own
    /// signing key as owner, and then opens the bridge with exactly those
    /// concrete Cells pinned as proof scopes. No other name, host, domain or
    /// identity is covered. All values come from trusted host configuration.
    ///
    /// `concreteDomains` names, per Cell, the domain its concrete instance
    /// carries when that is not `identityDomain` (a generic Cell type keeps its
    /// own domain). The description must carry exactly the expected domain.
    public func registerRemoteOwnedCompanionCells(host: String, identityDomain: String,
                                                  publisher: String, companions: [String],
                                                  concreteDomains: [String: String] = [:]) throws {
        let host = normalizedHostKey(host)
        func valid(_ name: String) -> Bool {
            !name.isEmpty && name.utf8.count <= 128 && UUID(uuidString: name) == nil
                && name.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" }
        }
        guard !host.isEmpty, valid(identityDomain), valid(publisher), companions.count <= 4,
              companions.allSatisfy(valid), Set(companions).count == companions.count,
              !companions.contains(publisher),
              concreteDomains.allSatisfy({ ([publisher] + companions).contains($0.key) && valid($0.value) })
        else { throw RemoteOwnedCompanionError.invalidPolicy }
        try withStateLock {
            // One domain per host: a second policy cannot silently retarget the first.
            if let existing = remoteOwnedCellDomains[host], existing != identityDomain,
               remoteOwnedCompanionCells[host]?.isEmpty == false {
                throw RemoteOwnedCompanionError.invalidPolicy
            }
            remoteOwnedCellDomains[host] = identityDomain
            remoteOwnedCompanionCells[host, default: [:]][publisher] = companions
            for (name, domain) in concreteDomains { remoteOwnedConcreteDomains[host, default: [:]][name] = domain }
        }
    }

    public func unregisterRemoteOwnedCompanionCells(host: String, publisher: String) {
        let host = normalizedHostKey(host)
        withStateLock {
            remoteOwnedCompanionCells[host]?[publisher] = nil
            if remoteOwnedCompanionCells[host]?.isEmpty != false {
                remoteOwnedCompanionCells[host] = nil
                remoteOwnedCellDomains[host] = nil
                remoteOwnedConcreteDomains[host] = nil
            }
        }
    }

    /// The trusted own-named-request scope for `name` on `host`, if host policy names it.
    private func remoteOwnNamedRequestScope(host: String?, name: String) -> (request: BridgeIdentityProofScope, describedDomain: String)? {
        guard let host else { return nil }
        let key = normalizedHostKey(host)
        return withStateLock {
            guard let domain = remoteOwnedCellDomains[key], let policy = remoteOwnedCompanionCells[key],
                  policy[name] != nil || policy.values.contains(where: { $0.contains(name) }) else { return nil }
            return (BridgeIdentityProofScope(domain: domain, resource: name),
                    remoteOwnedConcreteDomains[key]?[name] ?? domain)
        }
    }

    @discardableResult
    private func installRemoteCellHostRoute(
        _ host: String,
        route: RemoteCellHostRoute
    ) -> UInt64? {
        let normalizedHost = normalizedHostKey(host)
        guard !normalizedHost.isEmpty else { return nil }
        let installation = withStateLock { () -> (
            generation: UInt64,
            cached: [RemoteCellBridgeCacheEntry],
            pending: [PendingRemoteCellBridgeTask],
            previousGeneration: UInt64?
        ) in
            if remoteCellHostRoutes[normalizedHost] == route {
                return (
                    remoteCellHostRouteGenerations[normalizedHost] ?? 0,
                    [],
                    [],
                    nil
                )
            }
            let previousGeneration = remoteCellHostRoutes[normalizedHost] == nil
                ? nil
                : (remoteCellHostRouteGenerations[normalizedHost] ?? 0)
            remoteCellHostRouteGenerations[normalizedHost, default: 0] &+= 1
            remoteCellHostRoutes[normalizedHost] = route
            let entries = remoteCellBridgeCache.values.filter { $0.host == normalizedHost }
            for (key, entry) in remoteCellBridgeCache where entry.host == normalizedHost {
                retainRetiringBridge(entry.emit, key: key)
            }
            remoteCellBridgeCache = remoteCellBridgeCache.filter { $0.value.host != normalizedHost }
            // Cancellation does not release admission. The task's actual return
            // removes its generation-specific pending entry.
            let pending = pendingRemoteCellBridgeTasks.values.filter { $0.host == normalizedHost }
            return (
                remoteCellHostRouteGenerations[normalizedHost] ?? 0,
                entries,
                pending,
                previousGeneration
            )
        }
        installation.pending.forEach { $0.task.cancel() }
        installation.cached.forEach(retireRemoteCellBridge)
        if let previousGeneration = installation.previousGeneration {
            remoteBridgeConnectionPool.reset(
                host: normalizedHost,
                routeGeneration: previousGeneration
            )
        }
        return installation.generation
    }

#if DEBUG
    func setRemoteRouteInstalledHookForTesting(
        _ hook: (@Sendable (String, UInt64) async -> Void)?
    ) {
        withStateLock { remoteRouteInstalledHookForTesting = hook }
    }
#endif

    public func unregisterRemoteCellHost(_ host: String) {
        let normalizedHost = normalizedHostKey(host)
        guard normalizedHost.isEmpty == false else { return }
        let invalidated = withStateLock { () -> ([RemoteCellBridgeCacheEntry], [PendingRemoteCellBridgeTask], UInt64?) in
            guard remoteCellHostRoutes[normalizedHost] != nil else {
                return ([], [], nil)
            }
            let previousGeneration = remoteCellHostRouteGenerations[normalizedHost] ?? 0
            remoteCellHostRouteGenerations[normalizedHost, default: 0] &+= 1
            remoteCellHostRoutes[normalizedHost] = nil
            let entries = remoteCellBridgeCache.values.filter { $0.host == normalizedHost }
            for (key, entry) in remoteCellBridgeCache where entry.host == normalizedHost {
                retainRetiringBridge(entry.emit, key: key)
            }
            remoteCellBridgeCache = remoteCellBridgeCache.filter { $0.value.host != normalizedHost }
            // Cancellation does not release admission. The task's actual return
            // removes its generation-specific pending entry.
            let pending = pendingRemoteCellBridgeTasks.values.filter { $0.host == normalizedHost }
            return (entries, pending, previousGeneration)
        }
        invalidated.1.forEach { $0.task.cancel() }
        invalidated.0.forEach(retireRemoteCellBridge)
        if let previousGeneration = invalidated.2 {
            remoteBridgeConnectionPool.reset(
                host: normalizedHost,
                routeGeneration: previousGeneration
            )
        }
    }

    public func remoteCellHostRoutesSnapshot() -> [String: RemoteCellHostRoute] {
        withStateLock {
            remoteCellHostRoutes
        }
    }

    public func registeredTransportSchemesSnapshot() -> [String] {
        withStateLock {
            transports.keys.sorted()
        }
    }
    
    
    public func logAction(context: ConnectContext, action: String, param: String) {
        Task {
            let sourceID = (try? (await context.source) as? Emit)?.uuid ?? "source"
            let targetID = (try? await context.target)?.uuid ?? "target"
            let identityID = context.identity?.uuid ?? ""
            CellBase.diagnosticLog(
                "INTR:\(action):\(param):\(sourceID):\(targetID):\(identityID):\(Date().timeIntervalSince1970)",
                domain: .flow
            )
        }
        //INTeRaction:action:connectState:source:target:requester:connectState:timestamp
    }
    public func logReference(emitter: Emit) {
        CellBase.diagnosticLog("Cell reference type=\(String(describing: type(of: emitter)))", domain: .resolver)
    }
    
    public func namedCells(requester: Identity) async -> [String: String] {
        // check permissions
        return await auditor.namedCells()
    }
    
    /// Restores names a host has kept. Adds only: a name with a stored Cell keeps
    /// that Cell. With a scaffold owner set, only that owner may call this.
    public func setNamedCells(_ namedCells: [String : String], requester: Identity) async {
        if withStateLock({ scaffoldOwner }) != nil {
            guard await isProvenScaffoldOwner(requester, resource: "shared-names") else {
                CellBase.diagnosticLog(
                    "Refusing shared name table from identity=\(requester.uuid): not the scaffold owner",
                    domain: .resolver
                )
                return
            }
        }
        await auditor.setNamedCells(namedCells)
    }
    
    /// Names the Identity that owns this scaffold. It can be set once; only the
    /// same Identity is accepted again.
    public func setScaffoldOwner(_ owner: Identity) async throws {
        guard owner.signingPublicKeyFingerprint != nil,
              await requesterProvesSigningControl(owner, domain: "CellResolver", resource: "scaffold-owner") else {
            throw CellSetupError.ownerAuthorityUnavailable
        }
        try withStateLock {
            if let current = scaffoldOwner,
               current.uuid != owner.uuid
                || current.signingPublicKeyFingerprint != owner.signingPublicKeyFingerprint {
                throw CellSetupError.ownerAuthorityUnavailable
            }
            scaffoldOwner = owner
        }
    }

    private func isProvenScaffoldOwner(_ requester: Identity, resource: String) async -> Bool {
        guard let owner = withStateLock({ scaffoldOwner }),
              owner.uuid == requester.uuid,
              owner.signingPublicKeyFingerprint == requester.signingPublicKeyFingerprint else {
            return false
        }
        return await requesterProvesSigningControl(requester, domain: "CellResolver", resource: resource)
    }

    /// Removes a shared name on request from the Cell's owner or the scaffold
    /// owner, each proving their key. The Cell's stored data is not deleted. The
    /// resolver never does this on its own.
    public func removeSharedCellName(_ name: String, requester: Identity) async throws {
        guard let uuid = await auditor.celluuid(for: name) else {
            throw CellResolverError.cellNotFound
        }
        if await isProvenScaffoldOwner(requester, resource: "shared-name:\(name)") == false {
            let cell: Emit
            if let live = await auditor.loadCellInstance(forUUID: uuid) {
                cell = live
            } else if case .loaded(let stored) = await loadTypedEmitCellResult(with: uuid) {
                cell = stored
            } else {
                // Without the Cell nobody can show that they own it.
                throw CellSetupError.ownerAuthorityUnavailable
            }
            guard case .valid = try await validateIdentityUniqueOwner(cell, requester: requester) else {
                throw CellSetupError.ownerAuthorityUnavailable
            }
        }
        do {
            try await auditor.removeSharedName(name)
        } catch {
            throw CellSetupError.persistedCellUnavailable
        }
        await lifecycleTracker.untrackCell(uuid: uuid)
        CellBase.diagnosticLog(
            "Shared name \(name) removed from cell \(uuid) by identity=\(requester.uuid); stored data kept",
            domain: .resolver
        )
    }

    /// With `true`, a missing shared register is an error and no persistent
    /// shared Cell is created until `provisionSharedCellRegister` has run. A host
    /// with stored data sets this at start, before any lookup.
    public func requireSharedCellRegister(_ required: Bool) async {
        await auditor.setSharedRegisterMustExist(required)
    }

    /// Creates the shared register once, with the names restored so far. Part of
    /// explicitly provisioning a scaffold, never of a normal start.
    public func provisionSharedCellRegister() async throws {
        do {
            try await auditor.provisionSharedRegister()
        } catch {
            throw CellSetupError.persistedCellUnavailable
        }
    }

    public func identityNamedCells(requester: Identity) async -> [String : [String : String]] {
        
        return await auditor.identityNamedCells()
    }

    public func resolverRegistrySnapshot(requester: Identity) async -> CellResolverRegistrySnapshot {
        CellResolverRegistrySnapshot(
            resolves: await auditor.resolveSnapshots(),
            sharedNamedInstances: await auditor.sharedNamedInstanceSnapshots(),
            identityNamedInstances: await auditor.identityNamedInstanceSnapshots()
        )
    }
    
    public func setIdentityNamedCells(_ identityNamedCells: [String : [String : String]], requester: Identity) async {
        
        await auditor.setIdentityNamedCells(identityNamedCells)
    }

    public func replaceIdentityNamedCells(
        _ namedCells: [String: String],
        requester: Identity
    ) async throws {
        guard await requesterProvesSigningControl(requester, domain: "CellResolver", resource: "identity-mappings:\(requester.uuid)") else {
            CellBase.diagnosticLog(
                "Refusing identity mapping replacement without requester key proof identity=\(requester.uuid)",
                domain: .resolver
            )
            throw CellSetupError.ownerAuthorityUnavailable
        }
        await auditor.replaceIdentityNamedCells(namedCells, for: requester.uuid)
    }

    @discardableResult
    public func restoreIdentityNamedCellsFillingGaps(
        _ restored: [String: [String: String]],
        requester: Identity,
        authorization: CellResolverRecoveryAuthorization
    ) async throws -> [String: [String: String]] {
        guard await requesterProvesSigningControl(requester, domain: "CellResolver", resource: "identity-mappings:\(requester.uuid)") else {
            CellBase.diagnosticLog(
                "Refusing identity mapping recovery without requester key proof identity=\(requester.uuid)",
                domain: .resolver
            )
            throw CellSetupError.ownerAuthorityUnavailable
        }
        return await auditor.restoreIdentityNamedCellsFillingGaps(restored)
    }
}
