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

    /// The groups this resolver hosts. One table per resolver: a group cell
    /// reaches its group through `owningResolver`, never through a static.
    let groupTable = GroupResolverTable()
    var namedCellResolves = [String : CellResolve]()
    var loadCellFacilitators = [String : CellClusterFacilitator]()
    var resolverEmitter: FlowElementPusherCell? = nil
    private var resolverEmittersByIdentityUUID = [String: FlowElementPusherCell]()
    var transports = [String : BridgeTransportProtocol.Type]() // TODO: move this to auditor?
    private var remoteCellHostRoutes = [String : RemoteCellHostRoute]()
    private var remoteCellHostRouteGenerations = [String : UInt64]()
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
    
    public struct Config {
        public let endpoint: String
        public let identity: Identity
    }

    private init() {
        startLifecycleSweepLoop()
    }

    /// One construction of one Cell from a resolve. The Cell under
    /// construction claims the resolver in its initialiser; nothing else can.
    /// A claim is taken at most once, only by a Cell of exactly the resolve's
    /// type, and only until the construction returns, so child Cells and
    /// tasks that inherit the task-local value are never bound by it. The
    /// resolver is held weakly so an inherited value never keeps it alive.
    private final class CellConstructionClaim: @unchecked Sendable {
        private let lock = NSLock()
        private weak var resolver: CellResolver?
        private let cellType: ObjectIdentifier
        private weak var claimant: GeneralCell?
        private var isOpen = true

        init(resolver: CellResolver, cellType: Any.Type) {
            self.resolver = resolver
            self.cellType = ObjectIdentifier(cellType)
        }

        func claim(for cell: GeneralCell) -> CellResolver? {
            lock.lock()
            defer { lock.unlock() }
            guard isOpen, ObjectIdentifier(type(of: cell)) == cellType else {
                return nil
            }
            isOpen = false
            claimant = cell
            return resolver
        }

        /// Ends the construction and returns the Cell that took the claim.
        func close() -> GeneralCell? {
            lock.lock()
            defer { lock.unlock() }
            isOpen = false
            return claimant
        }
    }

    @TaskLocal private static var cellConstructionClaim: CellConstructionClaim?

    /// The resolver that is constructing `cell` in the current task, if
    /// `cell` is the Cell that construction is for. `GeneralCell` calls it in
    /// its initialisers, so a subclass that makes itself runtime ready from
    /// its own initialiser already has `owningResolver`.
    static func claimConstructingResolver(for cell: GeneralCell) -> CellResolver? {
        cellConstructionClaim?.claim(for: cell)
    }

    private func constructingCell(
        of cellType: OwnerInstantiable.Type,
        _ construct: () async throws -> OwnerInstantiable
    ) async rethrows -> OwnerInstantiable {
        let claim = CellConstructionClaim(resolver: self, cellType: cellType)
        let instance: OwnerInstantiable
        do {
            instance = try await Self.$cellConstructionClaim.withValue(claim, operation: construct)
        } catch {
            claim.close()?.releaseOwningResolver(self)
            throw error
        }
        // A Cell of the same type built inside the initialiser before
        // `super.init` takes the claim first. It is not the Cell this
        // resolver created.
        if let claimant = claim.close(), claimant !== (instance as AnyObject) {
            claimant.releaseOwningResolver(self)
        }
        return instance
    }

    /// Whether this resolver's instance table holds exactly this instance.
    private func holdsCellInstance(_ cell: Emit) async -> Bool {
        await auditor.loadCellInstance(forUUID: cell.uuid) === cell
    }

    /// Drops this resolver's binding on `cell` unless it still holds it.
    private func releaseOwningResolverUnlessHeld(_ cell: Emit) async {
        guard let generalCell = cell as? GeneralCell,
              await holdsCellInstance(cell) == false else {
            return
        }
        generalCell.releaseOwningResolver(self)
    }

    /// Runs one registration of a prepared Cell. If the registration fails
    /// and the Cell was not held before, the resolver gives the Cell up: a
    /// failed registration never leaves the Cell naming this resolver.
    private func registering(_ cell: Emit, _ register: () async throws -> Void) async throws {
        let wasHeld = await holdsCellInstance(cell)
        do {
            try await register()
        } catch {
            if wasHeld == false {
                (cell as? GeneralCell)?.releaseOwningResolver(self)
            }
            throw error
        }
    }

#if DEBUG
    /// Creates an isolated resolver for tests that exercise process-global
    /// runtime wiring without sharing named resolves or identity references.
    @_spi(Testing)
    public static func makeIsolatedForTesting() -> CellResolver {
        CellResolver()
    }
#endif

    /// An isolated resolver for the test rig in `CellBaseTestSupport`, in
    /// every build configuration. Package access: only CellBase,
    /// CellBaseTestSupport and this package's test targets can name it.
    /// `IsolatedGroupTestNode.makeIsolatedResolver(on:)` hands it on in
    /// public, so any target that links the CellBaseTestSupport product can
    /// make a resolver beside the shared one, in release builds too, as it
    /// can make the clocked test host. What keeps it out of production is
    /// that no production target links that product: checked for this
    /// package by Tests/Linux/PackageAccessCheck.swift, and a rule for any
    /// package that depends on this one.
    package static func makeIsolatedForTestSupport() -> CellResolver {
        CellResolver()
    }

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
            let deleted = await self.auditor.loadCellInstance(forUUID: receipt.resourceID)
            await self.auditor.evictCellInstance(uuid: receipt.resourceID)
            if let deleted {
                await self.releaseOwningResolverUnlessHeld(deleted)
            }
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
            await persistCellIfPossible(
                cell,
                preferredTypeName: record.cellTypeName,
                fallbackOwnerIdentityUUID: record.identityUUID
            )
        }
        await auditor.evictCellInstance(uuid: record.uuid)
        if let cell {
            await releaseOwningResolverUnlessHeld(cell)
        }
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

    @discardableResult
    private func persistCellIfPossible(
        _ cell: Emit,
        preferredTypeName: String? = nil,
        fallbackOwnerIdentityUUID: String? = nil
    ) async -> Bool {
        do {
            try await ensureCellRuntimeReady(cell)
        } catch {
            CellBase.diagnosticLog(
                "Refused to persist Cell \(cell.uuid) before runtime readiness: \(error)",
                domain: .lifecycle
            )
            return false
        }
        guard let tcUtility = self.tcUtility,
              let codableEmit = cell as? Codable else {
            return false
        }
        let typeName = preferredTypeName ?? typeNameFromRuntime(type(of: cell))
        await ensurePersistedCellMasterKeyLoaded()
        let writeOptions = persistenceWriteOptions(
            for: cell,
            fallbackOwnerIdentityUUID: fallbackOwnerIdentityUUID
        )
        storeTypedCellSerialised(
            tcUtility,
            cellName: typeName,
            cell: codableEmit,
            uuid: cell.uuid,
            options: writeOptions
        )
        await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
        return true
    }

    /// Log-and-continue write of a Cell snapshot, serialised per uuid with
    /// every other resolver write of the same Cell.
    private func storeTypedCellSerialised(
        _ tcUtility: TypedCellUtility,
        cellName: String,
        cell: Codable,
        uuid: String,
        options: CellStorageWriteOptions
    ) {
        PersistedCellWriteGate.shared.withExclusiveAccess(uuid: uuid) {
            tcUtility.storeAsTypedCell(cellName: cellName, cell: cell, uuid: uuid, options: options)
        }
    }

    /// Writes the current state of a declared-persistent Cell, reloads it
    /// through storage and compares the digest of the reloaded snapshot with
    /// the digest of the live Cell.
    ///
    /// Unlike `persistCellSnapshot`, a write that failed, was dropped or came
    /// back different is never reported as stored: every such case throws a
    /// `CellPersistVerificationError`. The digest, the encode and the
    /// read-back run as one step through `CellLargeStackCoding`.
    ///
    /// **Writers of one Cell are serialised.** The digest, the write and the
    /// read-back hold a per-uuid gate that `persistCellSnapshot`, the
    /// lifecycle persist and the first write of a new Cell also take. Two
    /// overlapping persists of the same Cell therefore run one after the
    /// other, each reads back its own write, and the snapshot that was
    /// encoded last is the one that stays in storage. The gate does not stop
    /// the Cell itself from being mutated while it is encoded; that fails
    /// with `.digestMismatch`.
    ///
    /// **A thrown error does not undo the write.** Storage is not restored to
    /// the previous snapshot. `CellPersistVerificationError
    /// .storedSnapshotMayHaveBeenReplaced` tells whether the stored snapshot
    /// can differ from what it was before the call. When it is `true`, the
    /// stored snapshot is unconfirmed: a caller that rolls its mutation back
    /// must persist the rolled-back state with this method again, and must
    /// not treat storage as known until one call has returned.
    ///
    /// The reloaded instance is only used for the comparison. It is not made
    /// runtime-ready, not registered and not handed out.
    ///
    /// - Returns: The verified digest of the stored snapshot.
    @discardableResult
    public func persistCellSnapshotVerified(_ cell: Emit) async throws -> Data {
        guard cell.persistancy == .persistant else {
            throw CellPersistVerificationError.cellNotPersistent
        }
        guard let verifiable = cell as? VerifiablePersistedState else {
            throw CellPersistVerificationError.cellNotVerifiable
        }
        guard let codableEmit = cell as? Codable else {
            throw CellPersistVerificationError.cellNotCodable
        }
        do {
            _ = try await prepareCellForRuntime(cell)
        } catch {
            CellBase.diagnosticLog(
                "Refused to persist Cell \(cell.uuid) before runtime readiness: \(error)",
                domain: .lifecycle
            )
            throw CellPersistVerificationError.runtimeNotReady(String(describing: error))
        }
        guard let tcUtility = self.tcUtility else {
            throw CellPersistVerificationError.storageNotConfigured
        }
        let uuid = cell.uuid
        let typeName = typeNameFromRuntime(type(of: cell))
        await ensurePersistedCellMasterKeyLoaded()
        let writeOptions = persistenceWriteOptions(for: cell, fallbackOwnerIdentityUUID: nil)

        // No suspension point between the digest and the read-back: the whole
        // step runs synchronously on the large stack, inside the gate.
        let verifiedDigest: Data
        do {
            verifiedDigest = try CellLargeStackCoding.run {
                try PersistedCellWriteGate.shared.withExclusiveAccess(uuid: uuid) {
                    try Self.writeAndVerifySnapshot(
                        of: verifiable,
                        codable: codableEmit,
                        typeName: typeName,
                        uuid: uuid,
                        options: writeOptions,
                        through: tcUtility
                    )
                }
            }
        } catch let error as CellPersistVerificationError {
            if case .digestMismatch = error {
                CellBase.diagnosticLog(
                    "Persisted snapshot of Cell \(uuid) does not match the state that was written",
                    domain: .lifecycle
                )
            }
            throw error
        }
        await lifecycleTracker.touchPersistedCell(uuid: uuid)
        return verifiedDigest
    }

    /// Digest, write, read-back and comparison. Runs with the write gate of
    /// `uuid` held.
    private static func writeAndVerifySnapshot(
        of verifiable: VerifiablePersistedState,
        codable: Codable,
        typeName: String,
        uuid: String,
        options: CellStorageWriteOptions,
        through tcUtility: TypedCellUtility
    ) throws -> Data {
        let expectedDigest: Data
        do {
            expectedDigest = try verifiable.persistedStateDigest()
        } catch {
            throw CellPersistVerificationError.digestFailed(String(describing: error))
        }

        do {
            try tcUtility.storeTypedCellOrThrow(
                cellName: typeName,
                cell: codable,
                uuid: uuid,
                options: options
            )
        } catch {
            throw CellPersistVerificationError.writeFailed(String(describing: error))
        }

        let storedCell: Emit
        switch tcUtility.loadTypedEmitCellResult(with: uuid) {
        case .loaded(let loaded):
            storedCell = loaded
        case .missing:
            throw CellPersistVerificationError.readBackMissing
        case .unavailable:
            throw CellPersistVerificationError.readBackUnavailable
        }
        guard let storedVerifiable = storedCell as? VerifiablePersistedState else {
            throw CellPersistVerificationError.readBackNotVerifiable
        }
        let storedDigest: Data
        do {
            storedDigest = try storedVerifiable.persistedStateDigest()
        } catch {
            throw CellPersistVerificationError.readBackDigestFailed(String(describing: error))
        }
        guard storedDigest == expectedDigest else {
            throw CellPersistVerificationError.digestMismatch(
                expected: expectedDigest,
                stored: storedDigest
            )
        }
        return expectedDigest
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
        requiredRemoteRouteGeneration: UInt64? = nil
    ) async throws -> Emit {
        try Task.checkCancellation()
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
            let cacheKey = remoteCellBridgeCacheKey(
                endpoint: logicalEndpoint,
                principal: principal,
                routeSnapshot: routeSnapshot
            )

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
                        routeSnapshot: routeSnapshot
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

    private func makeCurrentRemoteCellBridgeEmit(
        for endpointUrl: URL,
        logicalEndpoint: String,
        principal: ProvenRemoteBridgePrincipal,
        routeSnapshot: RemoteCellHostRouteSnapshot
    ) async throws -> Emit {
        try Task.checkCancellation()
        let bridge = try await makeRemoteCellBridgeEmit(
            for: endpointUrl,
            logicalEndpoint: logicalEndpoint,
            principal: principal,
            routeSnapshot: routeSnapshot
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
        components.port = cellEndpointURL.port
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
        components.port = cellEndpointURL.port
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
                if cell.cellScope == .identityUnique {
                    guard try await validatesIdentityUniqueDirectReferenceAccess(
                        cell,
                        requester: identity
                    ) else {
                        throw CellSetupError.ownerAuthorityUnavailable
                    }
                }
                if let endpoint = await auditor.cellname(for: cell.uuid),
                   let resolve = await auditor.loadNamedResolve(endpoint) {
                    // Addressing a named cell by its UUID must not get
                    // around the strict owner policy of its resolve.
                    try await refuseStrictOwnerMismatch(cell, resolve: resolve, endpoint: endpoint, site: "live")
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
            if let cell = await loadCellFromMemory(name:reference) {
                if await shouldRefreshSharedCell(cell, for: resolve) {
                    // A strict resolve never drops a live cell because its
                    // owner differs: it refuses and leaves the cell alone.
                    try refuseOwnerMismatchIfStrict(resolve, endpoint: reference, cellUUID: cell.uuid, site: "live")
                    // Unreachable for a strict resolve: the line above threw.
                    await auditor.unregisterSharedReference(endpoint: reference)
                    await releaseOwningResolverUnlessHeld(cell)
                } else {
                    await applyLifecycleTrackingIfNeeded(
                        cell: cell,
                        resolve: resolve,
                        endpoint: reference,
                        identity: identity
                    )
                    return cell
                }
            }
            
            if resolve?.cellPersistancy == .persistant,
               let cell = try await loadCellFromPersistance(uuid: reference) {
                // A strict resolve never gets here with a mismatched cell:
                // the stored-cell loader refuses it before the cell is made
                // runtime-ready, registered or lifecycle-tracked.
                if await shouldRefreshSharedCell(cell, for: resolve) {
                    _ = deletePersistedCellData(uuid: cell.uuid)
                    await auditor.unregisterSharedReference(endpoint: reference)
                    await releaseOwningResolverUnlessHeld(cell)
                } else {
                    CellBase.diagnosticLog("Loaded persisted cell named \(reference)", domain: .resolver)
                    await applyLifecycleTrackingIfNeeded(
                        cell: cell,
                        resolve: resolve,
                        endpoint: reference,
                        identity: identity
                    )
                    return cell
                }
            }

            let emitter: Emit
            if resolve?.cellPersistancy == .persistant {
                emitter = try await cellLoadingSequence(key: reference, loaders: [
                    loadCellFromMemory(name:),
                    loadCellFromPersistance(uuid:),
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
        case .identityUnique:
            if let existingUUID = await auditor.loadIdentityCellUuid(
                name: reference,
                identity: identity
            ) {
                if let cell = await auditor.loadIdentityCellInstance(
                    name: reference,
                    identity: identity
                ) {
                    switch try await validateIdentityUniqueOwner(cell, requester: identity) {
                    case .valid:
                        await applyLifecycleTrackingIfNeeded(
                            cell: cell,
                            resolve: resolve,
                            endpoint: reference,
                            identity: identity
                        )
                        return cell
                    case .mismatchedReference:
                        await auditor.unregisterIdentityReference(
                            uuid: existingUUID,
                            name: reference,
                            identity: identity
                        )
                        await releaseOwningResolverUnlessHeld(cell)
                    case .authorityUnproven:
                        throw CellSetupError.ownerAuthorityUnavailable
                    }
                }
                if await auditor.loadIdentityCellUuid(name: reference, identity: identity) != nil {
                    do {
                        let cell = try await loadPersonalCellFromPersistance(
                            name: reference,
                            identity: identity
                        )
                        await applyLifecycleTrackingIfNeeded(
                            cell: cell,
                            resolve: resolve,
                            endpoint: reference,
                            identity: identity
                        )
                        return cell
                    } catch PersonalCellPersistenceLoadError.missing,
                            PersonalCellPersistenceLoadError.ownerReferenceMismatch {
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
    private func loadPersonalCellFromPersistance(name: String, identity: Identity) async throws -> Emit {
        guard let uuid = await auditor.loadIdentityCellUuid(name: name, identity: identity),
              tcUtility != nil || CellBase.typedCellUtility != nil else {
            throw PersonalCellPersistenceLoadError.unavailable
        }
        let emitCell: Emit
        switch await loadTypedEmitCellResult(with: uuid) {
        case .loaded(let loaded):
            emitCell = loaded
        case .missing:
            throw PersonalCellPersistenceLoadError.missing
        case .unavailable:
            throw PersonalCellPersistenceLoadError.unavailable
        }

        // A persisted identity-unique mapping is metadata, not proof that
        // the active requester owns the decoded Cell. Validate the stored
        // signing identity before runtime readiness, because readiness may
        // restore resolver mappings or install other process-wide state.
        switch try await validateIdentityUniqueOwner(emitCell, requester: identity) {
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

        _ = try await prepareCellForRuntime(emitCell)
        try await registering(emitCell) { try await auditor.registerReference(emitCell) }
        await lifecycleTracker.touchPersistedCell(uuid: uuid)
        return emitCell
    }
    private func loadCellFromPersistance(name: String) async throws -> Emit? {
        try await loadTypedEmitCell(with: name)
    }
    

    private func refuseOwnerMismatchIfStrict(
        _ resolve: CellResolve?,
        endpoint: String,
        cellUUID: String,
        site: String
    ) throws {
        guard let resolve, resolve.ownerPolicy == .strict else { return }
        CellBase.diagnosticLog(
            "Refusing \(site) cell with owner mismatch under strict owner policy endpoint=\(endpoint) cell=\(cellUUID)",
            domain: .resolver
        )
        throw CellResolveOwnerPolicyError.ownerMismatch(endpoint: endpoint)
    }

    /// Throws `ownerMismatch` when `resolve` is a strict scaffold-unique
    /// resolve and `cell` is not provably owned by the resolve owner. Does
    /// nothing for any other resolve.
    private func refuseStrictOwnerMismatch(
        _ cell: Emit,
        resolve: CellResolve?,
        endpoint: String,
        site: String
    ) async throws {
        guard let resolve,
              resolve.ownerPolicy == .strict,
              resolve.cellScope == .scaffoldUnique,
              await strictOwnerMatches(cell, resolve: resolve) == false else {
            return
        }
        try refuseOwnerMismatchIfStrict(resolve, endpoint: endpoint, cellUUID: cell.uuid, site: site)
    }

    /// The strict owner comparison. It fails closed: the cell's owner must
    /// be readable and must carry the resolve owner's UUID *and* signing key
    /// fingerprint. A missing key on either side, an owner that cannot be
    /// read, or a cell type whose owner cannot be established all count as a
    /// mismatch.
    private func strictOwnerMatches(_ cell: Emit, resolve: CellResolve) async -> Bool {
        let cellOwner: Identity
        if let generalCell = cell as? GeneralCell {
            cellOwner = generalCell.storedOwnerIdentity
        } else if let owner = try? await cell.getOwner(requester: resolve.owner) {
            cellOwner = owner
        } else {
            return false
        }
        return cellOwner.referencesSameSigningIdentity(as: resolve.owner)
    }

    private func shouldRefreshSharedCell(_ cell: Emit, for resolve: CellResolve?) async -> Bool {
        guard let resolve,
              resolve.cellScope == .scaffoldUnique else {
            return false
        }
        if resolve.ownerPolicy == .strict {
            return await strictOwnerMatches(cell, resolve: resolve) == false
        }
        guard let generalCell = cell as? GeneralCell else {
            return false
        }
        guard let owner = try? await generalCell.getOwner(requester: resolve.owner) else {
            return false
        }
        return owner.uuid != resolve.owner.uuid
    }
    
    private func createCell(reference: String, requester: Identity) async throws -> Emit {
        guard let resolve = await auditor.loadNamedResolve(reference) else {
            print("Error cell not found for: \(reference) at create cell")
            throw CellResolverError.cellNotFound
        }
        await ensurePersistedCellMasterKeyLoaded()
        let instance = try await constructingCell(of: resolve.cellType) { try await resolve.new(requester: requester) }
        
        guard let emitCell = instance as? Emit else {
            print("Error cell not found for: \(reference) at create cell(2)")
            throw CellResolverError.cellNotFound
        }
        _ = try await prepareCellForRuntime(emitCell)
        try await registering(emitCell) { try await auditor.registerReference(emitCell) }
        return emitCell
    }
    
    private func createAndRegisterCell(reference: String) async throws -> Emit? {
        guard let resolve = await auditor.loadNamedResolve(reference) else {
            print("Error cell not found for: \(reference) at create and register cell")
            throw CellResolverError.cellNotFound
        }
        await ensurePersistedCellMasterKeyLoaded()
        let instance = try await constructingCell(of: resolve.cellType) { try await resolve.new() }
        guard let cell = instance as? Emit else {
            print("Error cell not found for: \(reference) at create and register cell(2)")
            throw CellResolverError.cellNotFound
        }
        cell.cellScope = resolve.cellScope
        cell.persistancy = resolve.cellPersistancy
        _ = try await prepareCellForRuntime(cell)
        do {
            try await registering(cell) { try await auditor.registerReference(cell, endpoint: reference) }
        } catch ResolverAuditor.AuditorError.registerAtAlreadyTakenEndpoint {
            // Another concurrent requester's first resolve of this named cell
            // won the race to register it between our lookup and our own
            // register call. Discard this redundant instance rather than
            // failing the resolve outright, and hand back the winner so both
            // requesters share the same shared Cell.
            await auditor.evictCellInstance(uuid: cell.uuid)
            return await loadCellFromMemory(name: reference)
        }

        var flowElement = FlowElement(title: "Resolver event", content: .string("registered_named_cell"), properties: FlowElement.Properties(type: .event, contentType: .string))
        flowElement.topic = "register"
        if let resolverEmitter = withStateLock({ self.resolverEmitter })
        {
             resolverEmitter.pushFlowElement(flowElement, requester: resolverEmitter.owner)
        }
        
        if resolve.cellPersistancy == .persistant,
           let tcUtility = self.tcUtility,
           let codableEmit = cell as? Codable
        {
            let typeName = String(String(describing: instance.self).split(separator: ".").last ?? "err")
            await ensurePersistedCellMasterKeyLoaded()
            storeTypedCellSerialised(
                tcUtility,
                cellName: typeName,
                cell: codableEmit,
                uuid: cell.uuid,
                options: persistenceWriteOptions(
                    for: cell,
                    fallbackOwnerIdentityUUID: nil
                )
            )
            await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
        }
        
        return cell
    }
    
    private func createAndRegisterPersonalCell(endpoint: String, identity: Identity) async throws -> Emit {
        guard let resolve = await auditor.loadNamedResolve(endpoint) else {
            print("Error cell not found for: \(endpoint) at create and register personal cell")
            throw CellResolverError.cellNotFound
        }
        guard await requesterProvesSigningControl(identity, domain: resolve.identityDomain, resource: endpoint) else {
            throw CellSetupError.ownerAuthorityUnavailable
        }
        await ensurePersistedCellMasterKeyLoaded()
        let instance = try await constructingCell(of: resolve.cellType) { try await resolve.new(requester: identity) }
        guard let cell = instance as? Emit else {
            print("Error cell not found for: \(endpoint) at create and register personal cell (2)")
            throw CellResolverError.cellNotFound
        }
        cell.cellScope = resolve.cellScope
        cell.persistancy = resolve.cellPersistancy
        _ = try await prepareCellForRuntime(cell)
        do {
            try await registering(cell) {
                try await auditor.registerPersonalReference(cell, endpoint: endpoint, identity: identity)
            }
        } catch ResolverAuditor.AuditorError.registerAtAlreadyTakenEndpoint {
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
        // Push notification for updated personal cell register
        var flowElement = FlowElement(title: "Resolver event", content: .string("registered_identity_named_cell"), properties: FlowElement.Properties(type: .event, contentType: .string))
        flowElement.topic = "register"
        if let resolverEmitter = withStateLock({ self.resolverEmitter })
        {
             resolverEmitter.pushFlowElement(flowElement, requester: resolverEmitter.owner)
        }
        
        if resolve.cellPersistancy == .persistant,
           let tcUtility = self.tcUtility,
           let codableEmit = cell as? Codable
        {
            let typeName = String(String(describing: instance.self).split(separator: ".").last ?? "err")
            await ensurePersistedCellMasterKeyLoaded()
            storeTypedCellSerialised(
                tcUtility,
                cellName: typeName,
                cell: codableEmit,
                uuid: cell.uuid,
                options: persistenceWriteOptions(
                    for: cell,
                    fallbackOwnerIdentityUUID: identity.uuid
                )
            )
            await lifecycleTracker.touchPersistedCell(uuid: cell.uuid)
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
        routeSnapshot: RemoteCellHostRouteSnapshot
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
        let bridgeConfig = BridgeBase.Config(
            owner: identity,
            contractTemplate: await Agreement(),
            uuid: cellBridgeUUID,
            transport: transport,
            connection: .outbound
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
        components.port = cellEndpointURL.port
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
        try await addCellResolve(
            name: name,
            cellScope: cellScope,
            persistency: persistency,
            identityDomain: identityDomain,
            lifecyclePolicy: lifecyclePolicy,
            ownerPolicy: .vaultManaged,
            type: type
        )
    }

    /// Registers a named resolve whose owner is looked up in the default
    /// identity vault by `identityDomain`, under the given owner policy.
    /// With `.strict` the identity must already exist: a missing (for
    /// example mistyped) identity domain throws
    /// `CellResolveOwnerPolicyError.ownerIdentityNotFound` and creates nothing.
    public func addCellResolve<T>(
        name: String,
        cellScope: CellUsageScope = .template,
        persistency: Persistancy = .ephemeral,
        identityDomain: String = "scaffold",
        lifecyclePolicy: CellLifecyclePolicy? = nil,
        ownerPolicy: CellResolveOwnerPolicy,
        type: T.Type
    ) async throws where T : Emit & OwnerInstantiable {
        let resolve = try await CellResolve(
            name: name,
            cellType: type,
            cellScope: cellScope,
            percistancy: persistency,
            lifecyclePolicy: lifecyclePolicy,
            identityDomain: identityDomain,
            ownerPolicy: ownerPolicy,
            resolver: self
        )
        try await storeCellResolve(resolve, persistency: persistency, type: type)
    }

    /// Registers a named resolve with an explicit owner. The default identity
    /// vault is not consulted and no identity is created. The policy defaults
    /// to `.strict`; with `.vaultManaged` the explicit owner is only the
    /// starting value and `refreshNamedResolveOwnersFromCurrentVault` may
    /// replace it with the vault identity for `identityDomain`.
    public func addCellResolve<T>(
        name: String,
        cellScope: CellUsageScope = .template,
        persistency: Persistancy = .ephemeral,
        identityDomain: String = "scaffold",
        lifecyclePolicy: CellLifecyclePolicy? = nil,
        owner: Identity,
        ownerPolicy: CellResolveOwnerPolicy = .strict,
        type: T.Type
    ) async throws where T : Emit & OwnerInstantiable {
        let resolve = CellResolve(
            name: name,
            cellType: type,
            cellScope: cellScope,
            percistancy: persistency,
            lifecyclePolicy: lifecyclePolicy,
            identityDomain: identityDomain,
            owner: owner,
            ownerPolicy: ownerPolicy,
            resolver: self
        )
        try await storeCellResolve(resolve, persistency: persistency, type: type)
    }

    private func storeCellResolve<T>(
        _ resolve: CellResolve,
        persistency: Persistancy,
        type: T.Type
    ) async throws where T : Emit & OwnerInstantiable {
        // Strict compares signing keys, so an owner without one could never
        // match any cell. Refuse at registration instead of at first lookup.
        if resolve.ownerPolicy == .strict, resolve.owner.signingPublicKeyFingerprint == nil {
            throw CellResolveOwnerPolicyError.ownerSigningKeyMissing(identityDomain: resolve.identityDomain)
        }
        guard persistency == .persistant else {
            try await auditor.storeNamedResolve(resolve: resolve)
            return
        }
        // The auditor checks the name, registers the decoder and stores the
        // resolve as one step. A taken name is refused before the decoder
        // table is touched, and a decoder failure leaves no stored resolve
        // behind that could never load its persisted cells.
        try await auditor.storeNamedResolve(resolve: resolve) {
            try self.registerPersistedCellType(type)
        }
    }

    /// Registers the decoder for a persisted cell type under its coding name,
    /// `String(describing: type)`.
    ///
    /// Idempotent: one type may back several persistent resolves, and each
    /// `addCellResolve` registers it again. Two different types that share a
    /// coding name still throw, because only one of them could be decoded.
    /// A type that is not `Codable` has no persisted form and is left alone.
    /// Safe to call from any thread; the utility guards its decoder table.
    public func registerPersistedCellType(_ type: Any.Type) throws {
        guard let codableType = type as? Codable.Type else {
            return
        }
        guard let tcUtility = tcUtility else {
            throw CellSetupError.missingPersistanceUtility
        }
        try tcUtility.registerIfNeeded(
            name: String(describing: type),
            type: codableType)
    }

    /// The owner policy stored on the named resolve, or `nil` when no resolve
    /// is registered under `name`.
    public func resolveOwnerPolicy(named name: String) async -> CellResolveOwnerPolicy? {
        await auditor.loadNamedResolve(name)?.ownerPolicy
    }

    /// Re-reads the owner of every vault-managed named resolve from the
    /// current default identity vault, creating the identity when missing.
    /// Strict resolves are skipped: no lookup, no creation, no replacement.
    public func refreshNamedResolveOwnersFromCurrentVault() async {
        guard let identityVault = CellBase.defaultIdentityVault else {
            return
        }
        let resolves = await auditor.namedResolves()
        for resolve in resolves where resolve.ownerPolicy != .strict {
            guard let identity = await identityVault.identity(
                for: resolve.identityDomain,
                makeNewIfNotFound: true
            ) else {
                continue
            }
            resolve.replaceOwnerFromVault(identity)
        }
    }
    
    public func registerNamedEmitCell(name: String, emitCell: Emit, scope: CellUsageScope = .scaffoldUnique /*, persistancy: Persistancy = .ephemeral */, identity: Identity) async throws {
        if scope == .identityUnique {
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
            try await registering(emitCell) { try await auditor.registerReference(emitCell, endpoint: name) }
            
        case .scaffoldUnique:
            try? await registering(emitCell) { try await auditor.registerReference(emitCell, endpoint: name) }
            
        case .identityUnique:
            try await registering(emitCell) {
                try await auditor.registerPersonalReference(emitCell, endpoint: name, identity: identity)
            }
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
        let unregistered = await auditor.loadCellInstance(forUUID: uuid)
        await auditor.unregisterReference(uuid: uuid)
        if let unregistered {
            await releaseOwningResolverUnlessHeld(unregistered)
        }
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
            resolverEmitter = nil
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
        groupTable.resetForTesting()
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

    /// As `loadTypedEmitCellResult(with:)`, through this resolver's own
    /// storage only: the storage `persistCellSnapshotVerified` writes to and
    /// reads back from. The process-wide utility is not consulted, so a cell
    /// that asks its own resolver is answered from its own resolver's files.
    func loadTypedEmitCellResultFromOwnStorage(with uuid: String) async -> TypedCellLoadResult {
        await ensurePersistedCellMasterKeyLoaded()
        guard let tcUtility else {
            return .unavailable
        }
        return tcUtility.loadTypedEmitCellResult(with: uuid)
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
        await restorePersistedNamedScaffoldCell(
            uuid: uuid, named: endpoint, as: expectedType, requester: requester,
            authorization: authorization, ownStorageOnly: false)
    }

    /// As `restorePersistedNamedScaffoldCell`, reading through this
    /// resolver's own storage only. The process-wide utility is not
    /// consulted: what is restored is the file `persistCellSnapshotVerified`
    /// writes for this resolver, also when another resolver's storage is the
    /// process default.
    func restorePersistedNamedScaffoldCellFromOwnStorage<T>(
        uuid: String,
        named endpoint: String,
        as expectedType: T.Type,
        requester: Identity,
        authorization: CellResolverRecoveryAuthorization
    ) async -> PersistedNamedScaffoldCellRestoreResult where T: Emit & OwnerInstantiable {
        await restorePersistedNamedScaffoldCell(
            uuid: uuid, named: endpoint, as: expectedType, requester: requester,
            authorization: authorization, ownStorageOnly: true)
    }

    /// Takes back a named resolve and whatever instance is registered under
    /// the name, so the name resolves to nothing again. Storage is not
    /// touched. For a caller that added the resolve and then could not put
    /// the cell it was for behind it: a name left with a resolve and no cell
    /// is given a new, empty cell by the first caller that resolves it.
    func withdrawCellResolve(named name: String) async {
        if let uuid = await auditor.celluuid(for: name) {
            let held = await auditor.loadCellInstance(forUUID: uuid)
            await auditor.unregisterSharedReference(endpoint: name)
            if let held {
                await releaseOwningResolverUnlessHeld(held)
            }
            await lifecycleTracker.untrackCell(uuid: uuid)
        }
        await auditor.removeNamedResolve(name)
    }

    /// The instance registered under `name` now. Never loads and never
    /// builds one.
    func liveNamedCell(named name: String) async -> Emit? {
        guard let uuid = await auditor.celluuid(for: name) else { return nil }
        return await auditor.loadCellInstance(forUUID: uuid)
    }

    private func restorePersistedNamedScaffoldCell<T>(
        uuid: String,
        named endpoint: String,
        as expectedType: T.Type,
        requester: Identity,
        authorization: CellResolverRecoveryAuthorization,
        ownStorageOnly: Bool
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
        guard resolve.owner.uuid == requester.uuid,
              let resolveOwnerFingerprint = resolve.owner.signingPublicKeyFingerprint,
              resolveOwnerFingerprint == requester.signingPublicKeyFingerprint else {
            return .rejected(.resolveOwnerMismatch)
        }

        let emitCell: Emit
        let found = ownStorageOnly
            ? await loadTypedEmitCellResultFromOwnStorage(with: uuid)
            : await loadTypedEmitCellResult(with: uuid)
        switch found {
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
            try await registering(emitCell) {
                try await auditor.registerPersistedNamedReference(emitCell, endpoint: endpoint)
            }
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
        let emitCell: Emit
        switch await loadTypedEmitCellResult(with: uuid) {
        case .loaded(let loaded):
            emitCell = loaded
        case .missing:
            return nil
        case .unavailable:
            throw CellSetupError.persistedCellUnavailable
        }
        if emitCell.cellScope == .identityUnique {
            guard let requester else {
                throw CellSetupError.ownerAuthorityUnavailable
            }
            if isUUID(reference) {
                guard try await validatesIdentityUniqueDirectReferenceAccess(
                    emitCell,
                    requester: requester
                ) else {
                    throw CellSetupError.ownerAuthorityUnavailable
                }
            } else {
                guard case .valid = try await validateIdentityUniqueOwner(
                    emitCell,
                    requester: requester
                ) else {
                    throw CellSetupError.ownerAuthorityUnavailable
                }
            }
        }
        let endpoint = isUUID(reference) ? await auditor.cellname(for: uuid) : reference
        if let endpoint {
            // Before runtime readiness, registration and lifecycle tracking:
            // a refused cell must leave no trace in the resolver, whether it
            // was addressed by name or by UUID.
            try await refuseStrictOwnerMismatch(
                emitCell,
                resolve: await auditor.loadNamedResolve(endpoint),
                endpoint: endpoint,
                site: "stored"
            )
        }
        _ = try await prepareCellForRuntime(emitCell)
        try await registering(emitCell) { try await auditor.registerReference(emitCell, endpoint: reference) }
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
        return emitCell
    }

    private func validateIdentityUniqueOwner(
        _ emitCell: Emit,
        requester: Identity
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
        guard let generalCell = emitCell as? GeneralCell else {
            return false
        }
        return await generalCell.hasVerifiedAuthorizationContract(for: requester)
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
        let emitCell: Emit
        switch await loadTypedEmitCellResult(with: uuid) {
        case .loaded(let loaded):
            emitCell = loaded
        case .missing:
            return nil
        case .unavailable:
            throw CellSetupError.persistedCellUnavailable
        }
        if emitCell.cellScope == .identityUnique {
            throw CellSetupError.ownerAuthorityUnavailable
        }
        try await refuseStrictOwnerMismatch(
            emitCell,
            resolve: await auditor.loadNamedResolve(name),
            endpoint: name,
            site: "stored"
        )
        _ = try await prepareCellForRuntime(emitCell)
        try await registering(emitCell) { try await auditor.registerReference(emitCell, endpoint: uuid) }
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
        return emitCell
    }

    private func prepareCellForRuntime(_ cell: Emit) async throws -> Emit {
        // A Cell knows its resolver before any runtime binding is installed.
        // The first live resolver keeps the Cell: registering an instance
        // another resolver already owns does not move it.
        if let generalCell = cell as? GeneralCell,
           generalCell.adoptOwningResolver(self) == false {
            CellBase.diagnosticLog(
                "Cell \(cell.uuid) stays with the resolver that already hosts it",
                domain: .resolver
            )
        }
        do {
            try await ensureCellRuntimeReady(cell)
        } catch {
            await releaseOwningResolverUnlessHeld(cell)
            throw error
        }
        return cell
    }

    /// Runtime readiness alone. It does not make this resolver the Cell's
    /// owning resolver: persisting a Cell is not hosting it.
    private func ensureCellRuntimeReady(_ cell: Emit) async throws {
        if let runtimeReadyCell = cell as? CellRuntimeReady {
            try await runtimeReadyCell.ensureRuntimeReady()
        }
    }

    public func registerRemoteCellHost(_ host: String, route: RemoteCellHostRoute = RemoteCellHostRoute()) {
        _ = installRemoteCellHostRoute(host, route: route)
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
    
    public func setNamedCells(_ namedCells: [String : String], requester: Identity) async {

        
        await auditor.setNamedCells(namedCells)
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
