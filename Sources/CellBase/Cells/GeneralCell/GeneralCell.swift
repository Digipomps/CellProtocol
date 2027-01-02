// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

enum GeneralCellErrors: Error {
    case noPublisherForLabel
    case flowBufferOverflow
    case noSchemaForKey
}

public enum CellRuntimeBindingError: Error {
    case setupRefused
}

private actor CellBindingRefusals {
    private var rows: [ValueType] = []
    func record(key: String, operation: String, condition: String, requester: String) {
        rows.append(.object(["key": .string(key), "operation": .string(operation),
                             "condition": .string(condition), "requesterUUID": .string(requester),
                             "runtimeToken": .string("missingOrUnauthorized")]))
    }
    func snapshot() -> [ValueType] { rows }
    func count() -> Int { rows.count }
}

/// A signing reference, never a credential. Only GeneralCell can authorize a fact lookup.
public struct VerifiedAdmissionSubject: Sendable {
    public let uuid: String
    public let signingKeyFingerprint: String

    let checkingInstalledContract: Bool

    let renewingInstalledContract: Bool

    fileprivate init?(_ identity: Identity, checkingInstalledContract: Bool, renewingInstalledContract: Bool = false) {
        self.renewingInstalledContract = renewingInstalledContract
        self.checkingInstalledContract = checkingInstalledContract
        guard let fingerprint = identity.signingPublicKeyFingerprint else { return nil }
        uuid = identity.uuid
        signingKeyFingerprint = fingerprint
    }

    public func matches(_ identity: Identity) -> Bool {
        uuid == identity.uuid && signingKeyFingerprint == identity.signingPublicKeyFingerprint
    }
}

private extension AdmissionFactScope {
    var feedSubject: FeedAuthorizationRegistry.Subject {
        .init(uuid: uuid, signingKeyFingerprint: fingerprint)
    }
}

/// Runtime capability retained by the fact source. Only the condition travels on the wire.
public final class AdmissionFactHandle {
    public let condition: LookupCondition

    fileprivate init(path: String) {
        condition = LookupCondition(keypath: "target.\(path)", expectedValue: .bool(true))
    }
}

public enum AdmissionFactError: Error {
    case invalidRegistration
    case unknownFact
    case ownerProofRequired
}

public enum AgreementAdmissionPolicy: String, Codable, Sendable {
    case ownerApprovalRequired
    case automaticWhenConditionsMet
    case ownerPublishedRead
}

public protocol CellRuntimeReady: AnyObject {
    func ensureRuntimeReady() async throws
}

private actor CellRuntimeReadinessCoordinator {
    private var installed = false
    private var installation: Task<Void, Error>?

    func ensure(_ install: @escaping () async throws -> Void) async throws {
        if installed {
            return
        }
        if let installation {
            return try await installation.value
        }

        let task = Task {
            try await install()
        }
        installation = task
        do {
            try await task.value
            installed = true
            installation = nil
        } catch {
            installation = nil
            throw error
        }
    }
}

private final class CellRuntimeBindingInstallationToken: @unchecked Sendable {
    private let cellIdentifier: ObjectIdentifier
    private let lock = NSLock()
    private var active = true

    init(cell: GeneralCell) {
        cellIdentifier = ObjectIdentifier(cell)
    }

    func authorizes(_ cell: GeneralCell) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return active && cellIdentifier == ObjectIdentifier(cell)
    }

    func invalidate() {
        lock.lock()
        active = false
        lock.unlock()
    }
}

final class FlowBufferOverflowState: @unchecked Sendable {
    private let lock = NSLock()
    private var overflowed = false
    private var invalidated = false
    private var activeForwardReservations = 0
    private var drainWaiters = [CheckedContinuation<Void, Never>]()

    @discardableResult
    func markOverflow() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard overflowed == false else {
            return false
        }
        overflowed = true
        invalidated = true
        return true
    }

    func performIfNotOverflowed(_ operation: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard overflowed == false, invalidated == false else {
            return false
        }
        operation()
        return true
    }

    func reserveForwardIfNotOverflowed() -> FlowForwardReservation? {
        lock.lock()
        defer { lock.unlock() }
        guard overflowed == false, invalidated == false else {
            return nil
        }
        activeForwardReservations += 1
        return FlowForwardReservation(state: self)
    }

    func invalidate() {
        lock.lock()
        invalidated = true
        lock.unlock()
    }

    func waitForForwardReservationsToDrain() async {
        await withCheckedContinuation { continuation in
            lock.lock()
            guard activeForwardReservations > 0 else {
                lock.unlock()
                continuation.resume()
                return
            }
            drainWaiters.append(continuation)
            lock.unlock()
        }
    }

    fileprivate func isForwardReservationValid() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return invalidated == false && overflowed == false
    }

    fileprivate func releaseForwardReservation() {
        lock.lock()
        guard activeForwardReservations > 0 else {
            lock.unlock()
            return
        }
        activeForwardReservations -= 1
        let waiters: [CheckedContinuation<Void, Never>]
        if activeForwardReservations == 0 {
            waiters = drainWaiters
            drainWaiters.removeAll()
        } else {
            waiters = []
        }
        lock.unlock()
        waiters.forEach { $0.resume() }
    }

    func didOverflow() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return overflowed
    }
}

final class FlowForwardReservation: @unchecked Sendable {
    private let lock = NSLock()
    private var state: FlowBufferOverflowState?

    fileprivate init(state: FlowBufferOverflowState) {
        self.state = state
    }

    func shouldDeliver() -> Bool {
        lock.lock()
        let state = self.state
        lock.unlock()
        return state?.isForwardReservationValid() == true
    }

    func finish() {
        lock.lock()
        let state = self.state
        self.state = nil
        lock.unlock()
        state?.releaseForwardReservation()
    }

    deinit {
        finish()
    }
}


open class GeneralCell: CellProtocol, OwnerInstantiable, Codable, CellAuthorizationDeciding, CellRuntimeReady {
    static let flowEventBufferLimit = 256
    private static let missingIdentityVaultLogLock = NSLock()
    nonisolated(unsafe) private static var missingIdentityVaultLoggedUUIDs: Set<String> = []
    @TaskLocal private static var isEvaluatingAuthorizationConditions = false

    // A child task can inherit a task local. Permit one exact read and close
    // it when the condition returns, even if the reader was never reached.
    private final class AdmissionLookup: @unchecked Sendable {
        private let cell: ObjectIdentifier
        private let path: String
        let subject: VerifiedAdmissionSubject
        private let lock = NSLock()
        private var available = true
        private var answer: Bool?

        init(cell: GeneralCell, path: String, subject: VerifiedAdmissionSubject) {
            self.cell = ObjectIdentifier(cell)
            self.path = path
            self.subject = subject
        }

        func consume(on target: GeneralCell, key: String, requester: Identity) -> Bool {
            guard cell == ObjectIdentifier(target), path == key, subject.matches(requester) else { return false }
            return lock.withLock {
                guard available else { return false }
                available = false
                return true
            }
        }

        func record(_ value: Bool) { lock.withLock { answer = value } }

        func finish() -> Bool? {
            lock.withLock {
                available = false
                return answer
            }
        }
    }
    @TaskLocal private static var admissionLookup: AdmissionLookup?
    private let admissionTemplateLock = NSRecursiveLock()
    /// Its own lock, held only for a moment: storage may encode on another thread.
    private let unstoredWithdrawalsLock = NSLock()
    private var unstoredWithdrawals = UnstoredWithdrawals()
    private var lapseRevisions: [AdmissionFactScope: UInt64] = [:]
    private var admissionSelectionRevision: UInt64 = 0
    private var admissionHandles: [String: AdmissionFactHandle] = [:]
    private var admissionPaths: [String: String] = [:]
    private var admissionSelectionPaths = Set<String>()
    private let bindingRefusals = CellBindingRefusals()

    @TaskLocal private static var runtimeBindingInstallationToken: CellRuntimeBindingInstallationToken?
    @TaskLocal private static var attachedStatusTraversalVisitedCells: Set<ObjectIdentifier> = []

    var ttl = 7776000 // 90 days
    var schemaDict = Object()
    var schemaDescriptionDict = Object()
    private var operationSchemaDict = [String: [ExploreContractMethod: ValueType]]()
    private var cellScopeInternal: CellUsageScope
    public var cellScope: CellUsageScope {
        get {
            return cellScopeInternal
        }
        set {
            cellScopeInternal = newValue
            
        }
    }
    public var persistancy: Persistancy
    
    
    public func keys(requester: Identity) async throws -> [String] {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: "keys", requestedAccess: "r---")
        try await ensureRuntimeReady()
        let runtimeAvailable = await OwnerAttachExtensionRuntime.shared.host != nil
        return Array(schemaDict.keys.filter { !OwnerAttachExplore.contains($0) })
            + (runtimeAvailable ? OwnerAttachExplore.keys : [])
    }
    
    public func typeForKey(key: String, requester: Identity) async throws -> ValueType {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: key, requestedAccess: "r---")
        try await ensureRuntimeReady()
        if OwnerAttachExplore.contains(key) {
            guard await OwnerAttachExtensionRuntime.shared.host != nil else {
                throw GeneralCellErrors.noSchemaForKey
            }
            return OwnerAttachExplore.contract(for: key)
        }
        guard let schema = schemaDict[key] else {
            throw GeneralCellErrors.noSchemaForKey
        }
                
        return schema
    }

    public func contract(
        for key: String,
        method: ExploreContractMethod,
        requester: Identity
    ) async throws -> ValueType {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: key, requestedAccess: "r---")
        try await ensureRuntimeReady()
        if OwnerAttachExplore.contains(key) {
            guard await OwnerAttachExtensionRuntime.shared.host != nil,
                  OwnerAttachExplore.method(for: key) == method else {
                throw GeneralCellErrors.noSchemaForKey
            }
            return OwnerAttachExplore.contract(for: key)
        }
        guard let schema = operationSchemaDict[key]?[method] else {
            throw GeneralCellErrors.noSchemaForKey
        }
        return schema
    }

    public func operationContracts(requester: Identity) async throws -> [ValueType] {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: "operationContracts", requestedAccess: "r---")
        try await ensureRuntimeReady()
        let runtimeAvailable = await OwnerAttachExtensionRuntime.shared.host != nil
        let runtimeKeys = runtimeAvailable ? OwnerAttachExplore.keys : []
        let keys = Set(operationSchemaDict.keys.filter { !OwnerAttachExplore.contains($0) }).union(runtimeKeys)
        return keys.sorted().flatMap { key -> [ValueType] in
            if OwnerAttachExplore.contains(key) { return [OwnerAttachExplore.contract(for: key)] }
            return operationSchemaDict[key, default: [:]].keys
                .sorted { $0.rawValue < $1.rawValue }
                .compactMap { operationSchemaDict[key]?[$0] }
        }
    }

    /// Measures one invariant: **the surface a cell answers on is the surface
    /// Explore declares.**
    ///
    /// Missing/extra handlers and historical refused setup are reported:
    ///
    /// - `declaredOnly` — Explore promises a keypath that has no handler
    ///   wired. A caller who trusts the contract gets `KeyValueErrors.notFound`
    ///   at request time, which surfaces as a 500 far from the cause. A cell
    ///   that promises a keypath and does not deliver it is disqualified.
    /// - `interceptOnly` — a keypath answers but is undeclared. It works, but
    ///   no agent reading Explore can discover it, so it is not part of the
    ///   protocol in any useful sense.
    ///
    /// - `refused` — setup was denied; each row names its operation, key and
    ///   failed authorization condition. Historical refusals keep `ok=false`.
    ///
    /// This measures; it does not enforce. Nothing here changes registration,
    /// authorization or state, and no handler is invoked — the audit compares
    /// handler sets plus refusal diagnostics. Handler scope is keypath dictionaries, matching
    /// what `get` and `set` actually look up.
    public func registeredKeypathAudit() async -> ValueType {
        let refused = await bindingRefusals.snapshot()
        let registered = await intercepts.registeredKeypaths()
        var declared: Set<String> = []
        var declaredGet: Set<String> = []
        var declaredSet: Set<String> = []
        for (key, methods) in operationSchemaDict where !OwnerAttachExplore.contains(key) {
            for method in methods.keys {
                declared.insert(key)
                switch method {
                case .get: declaredGet.insert(key)
                case .set: declaredSet.insert(key)
                }
            }
        }
        var interceptGet = Set(registered.get.filter { !OwnerAttachExplore.contains($0) })
        var interceptSet = Set(registered.set.filter { !OwnerAttachExplore.contains($0) })
        // These two handlers live in GeneralCell's guarded get/set entrypoints,
        // not the intercept dictionary. Their metadata follows host lifetime.
        if await OwnerAttachExtensionRuntime.shared.host != nil {
            declaredGet.insert(OwnerAttachEntityExtensionHost.offerKeypath)
            declaredSet.insert(OwnerAttachEntityExtensionHost.acceptKeypath)
            interceptGet.insert(OwnerAttachEntityExtensionHost.offerKeypath)
            interceptSet.insert(OwnerAttachEntityExtensionHost.acceptKeypath)
        }

        func rows(_ keys: Set<String>, _ method: ExploreContractMethod) -> [ValueType] {
            keys.sorted().map { key in
                .object(["key": .string(key), "method": .string(method.rawValue)])
            }
        }

        let declaredOnly = rows(declaredGet.subtracting(interceptGet), .get)
            + rows(declaredSet.subtracting(interceptSet), .set)
        let interceptOnly = rows(interceptGet.subtracting(declaredGet), .get)
            + rows(interceptSet.subtracting(declaredSet), .set)
        let consistent = declaredGet.intersection(interceptGet).count
            + declaredSet.intersection(interceptSet).count

        var value: Object = [:]
        value["cell"] = .string(String(String(describing: type(of: self)).split(separator: ".").last ?? "GeneralCell"))
        value["uuid"] = .string(uuid)
        value["ok"] = .bool(declaredOnly.isEmpty && interceptOnly.isEmpty && refused.isEmpty)
        value["refused"] = .list(refused)
        value["consistent"] = .integer(consistent)
        value["declaredOnly"] = .list(declaredOnly)
        value["interceptOnly"] = .list(interceptOnly)
        return .object(value)
    }

    public func schemaDescriptionForKey(key: String, requester: Identity) async throws -> ValueType {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: key, requestedAccess: "r---")
        try await ensureRuntimeReady()
        if OwnerAttachExplore.contains(key) {
            guard await OwnerAttachExtensionRuntime.shared.host != nil else {
                throw GeneralCellErrors.noSchemaForKey
            }
            return .string(OwnerAttachExplore.summary(for: key))
        }
        guard let description = schemaDescriptionDict[key] else {
            throw GeneralCellErrors.noSchemaForKey
        }
        return description
    }

    public func registerExploreSchema(
        requester: Identity,
        key: String,
        schema: ValueType,
        description: ValueType = .string("*")
    ) async {
        if await isAllowedToSetupIntercepts(requester: requester, key: key, operation: "registerExploreSchema") {
            self.register(key: key, schema: schema, description: description)
        }
    }
    
    
    public func connectedLabels(requester: Identity) async -> [String] {

        if await validateAccess("r---", at: "connectedCellEmitters", for: requester) {
            return  await auditor.connectedLabels()
        }
        return [String]()
    }
    
    public func label(for uuid: String, requester: Identity) async -> String? {
        var label: String?
        if await validateAccess("r---", at: "labelForUuid", for: requester) {
        for currentLabel in await auditor.connectedLabels() {
            if let emitCell = await auditor.loadConnectedCellEmitterForLabel(currentLabel) {
                if emitCell.uuid == uuid {
                    label = currentLabel
                    break
                }
            }
        }
        }
        return label
    }
    
    public var uuid: String = UUID().uuidString
    public var name: String
    internal var owner: Identity
    private var storedTemplate: Agreement
    private var storedAdmissionPolicy: AgreementAdmissionPolicy
    public var agreementTemplate: Agreement {
        get { admissionTemplateLock.withLock { storedTemplate } }
        set { admissionTemplateLock.withLock { storedTemplate = newValue; admissionSelectionRevision += 1 } }
    }
    public var agreementAdmissionPolicy: AgreementAdmissionPolicy {
        get { admissionTemplateLock.withLock { storedAdmissionPolicy } }
        set { admissionTemplateLock.withLock { storedAdmissionPolicy = newValue; admissionSelectionRevision += 1 } }
    }
    var feedProperties = FeedProperties(endpoint: URL(string: "ws://localhost/dev/null"), type: .continous, mimetype: nil)

    // Publishers and Cancellables
    // Keep routing out of the payload. Filter before queuing or authorizing
    // delivery so even a revalidation challenge cannot reveal another event.
    private enum Publication {
        case ordinary(FlowElement)
        case admission(FlowElement, VerifiedAdmissionSubject)
    }
    private let feedPublisher = PassthroughSubject<Publication, Error>()
    let originSigning = CellOriginSigningState()

    private func sendAdmission(_ element: FlowElement, for identity: Identity?) {
        guard let identity, let subject = VerifiedAdmissionSubject(identity, checkingInstalledContract: false) else { return }
        feedPublisher.send(.admission(element, subject))
    }

    // An absorbing cell must never turn a private upstream event into a
    // broadcast, including when the upstream is a bridge.
    private static let admissionTopics: Set<String> = [
        "consent", "connect.challenge", "connect.rejected", "agreement.engagement", "developer.warning"
    ]

    private let feedAuthorizations = FeedAuthorizationRegistry()
    // Instance-local clock permits deterministic contract-expiry verification.
    // It is not encoded or exposed through Meddle/Explore.
    static let externalAdmissionClockTolerance: TimeInterval = 5
    var authorizationClock: () -> Date = Date.init
    var identityProofClock: () -> Date = Date.init
    public var identityDomain: String = "private"
    
//    internal let dispatchQueue = DispatchQueue.init(label: "General Cell dispatch queue")
    private var initialized = false
    
    private var intercepts = Intercepts()
    private var auditor = GeneralAuditor()
    private let pendingFlowObserverLock = NSLock()
    private var pendingFlowObserver: (() -> Void)?
    // Internal, instance-local observation seam: no wire or runtime policy change.
    var pendingFlowSubscriptionObservedForTesting: (() -> Void)? {
        get {
            pendingFlowObserverLock.lock()
            defer { pendingFlowObserverLock.unlock() }
            return pendingFlowObserver
        }
        set {
            pendingFlowObserverLock.lock()
            pendingFlowObserver = newValue
            pendingFlowObserverLock.unlock()
        }
    }
    private var persistedAuthorization = GeneralAuditor.AuthorizationSnapshot()
    private let persistedAuthorizationLock = NSLock()
    private let runtimeReadinessCoordinator = CellRuntimeReadinessCoordinator()
    
    
    
    
    required public init(owner: Identity) async {
        self.owner = owner
        self.storedTemplate = Agreement(owner: owner)
        self.storedAdmissionPolicy = .ownerApprovalRequired
        self.cellScopeInternal = .template
        self.persistancy = .ephemeral
        self.name = self.uuid
    }
    
    public func doneInitializing() {
        initialized = true
    }
    
    public func getOwner(requester: Identity) async throws  -> Identity {
        _ = requester
        return owner.publicIdentitySnapshot()
    }

    public var storedOwnerIdentity: Identity {
        owner.publicIdentitySnapshot()
    }

    /// Returns the process-local owner only while its attached vault can still
    /// prove control of the signing key stored in this Cell. Hosts use this
    /// during the second phase of persisted Cell rehydration, after the
    /// resolver has bound a verified requester with
    /// `bindStoredOwnerToRuntimeIdentity(_:)`.
    @_spi(HAVENRuntime)
    public func verifiedRuntimeOwnerIdentity() async -> Identity? {
        guard owner.identityVault != nil,
              await checkIdentityOrigin(owner, against: owner) else {
            return nil
        }
        return owner
    }

    /// Reattaches the persisted owner descriptor to a local runtime vault only
    /// after the candidate proves control of the same signing key.
    @_spi(HAVENRuntime) @discardableResult
    public func bindStoredOwnerToRuntimeIdentity(_ runtimeOwner: Identity) async -> Bool {
        guard identitiesReferenceSame(owner, runtimeOwner),
              runtimeOwner.identityVault != nil,
              await checkIdentityOrigin(runtimeOwner, against: owner) else {
            return false
        }
        // The requester has proven control of the owner key above. A bridge
        // vault is only a signing proxy back to a remote peer: it must not
        // replace a local vault already attached to the stored owner. The
        // owner object can be shared with the local session that created this
        // Cell; overwriting its vault with the proxy made that session unable
        // to sign its own origin proofs (HD-0455).
        guard Self.shouldRebindOwnerVault(existing: owner.identityVault, incoming: runtimeOwner.identityVault) else {
            return true
        }
        owner.identityVault = runtimeOwner.identityVault
        owner.homeVaultReference = runtimeOwner.homeVaultReference
        return true
    }

    /// For the resolver only: the requester has just proven control of the owner
    /// key for the named request that selected this Cell (fresh nonce, verified
    /// against the key whose fingerprint equals the stored owner's). Binds the
    /// runtime vault without a second, concrete challenge the remote requester
    /// cannot yet be bound to.
    func bindStoredOwnerAfterNamedRequestProof(_ runtimeOwner: Identity) -> Bool {
        guard identitiesReferenceSame(owner, runtimeOwner), runtimeOwner.identityVault != nil else {
            return false
        }
        if Self.shouldRebindOwnerVault(existing: owner.identityVault, incoming: runtimeOwner.identityVault) {
            owner.identityVault = runtimeOwner.identityVault
            owner.homeVaultReference = runtimeOwner.homeVaultReference
        }
        return true
    }

    /// A local vault is never displaced by a bridge signing proxy. Every other
    /// combination keeps the existing per-request rebinding.
    static func shouldRebindOwnerVault(existing: IdentityVaultProtocol?, incoming: IdentityVaultProtocol?) -> Bool {
        guard incoming is BridgeIdentityVault, let existing else { return true }
        return existing is BridgeIdentityVault
    }

    /// Returns true only when the requester references the stored owner and
    /// proves control of the corresponding signing key through its home vault.
    public func requesterProvesOwnership(_ requester: Identity) async -> Bool {
        guard identitiesReferenceSame(owner, requester) else {
            return false
        }
        return await checkIdentityOrigin(requester, against: owner)
    }

    /// Compatibility facade for hosts that predate the explicit runtime-binding API.
    /// This retains the same proof requirements as `bindStoredOwnerToRuntimeIdentity`.
    @available(*, deprecated, renamed: "bindStoredOwnerToRuntimeIdentity(_:)")
    @discardableResult
    public func restoreStoredOwnerIdentity(using candidate: Identity) async -> Bool {
        await bindStoredOwnerToRuntimeIdentity(candidate)
    }
    
    public init() async { // This should only be used while we are developing
        
        if let tmpOwner = await (CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: true)) {
            self.owner = tmpOwner
        } else {
            owner = Identity()
        }
        self.storedTemplate = Agreement(owner: owner)
        self.storedAdmissionPolicy = .ownerApprovalRequired
        CellBase.diagnosticLog("Created GeneralCell for owner \(owner.uuid)", domain: .lifecycle)
        self.cellScopeInternal = .template
        self.persistancy = .ephemeral
        self.name = self.uuid
    }
    
    deinit {
        CellBase.diagnosticLog("Deinitializing GeneralCell \(self.uuid)", domain: .lifecycle)
        // ...clean up...
        
    }
    
     enum CodingKeys: String, CodingKey
    {
        case uuid
        case owner
//        case name
        case contractTemplate
        case agreementAdmissionPolicy
        case magnetTemplates
        case toolTemplates
        case povTemplates
        case experiences
        case feedEndpoint
        case feedProperties
        case identityDomain
        case cellScope
        case persistancy
        case name
        case contracts
        case members
        case revokedBefore
        case factCutoffs
        case groupInvitations
    }
    
    public required init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        if values.contains(.uuid) {
            if let suppliedUuid = try? values.decode(String.self, forKey: .uuid) {
                uuid = suppliedUuid
            } else {
                uuid = UUID.init().uuidString
            }
        } else {
            uuid = UUID.init().uuidString
        }
        
        owner = try values.decode(Identity.self, forKey: .owner)
        
        storedTemplate = try values.decode(Agreement.self, forKey: .contractTemplate)
        storedAdmissionPolicy = try values.decodeIfPresent(
            AgreementAdmissionPolicy.self,
            forKey: .agreementAdmissionPolicy
        ) ?? .ownerApprovalRequired
        
        identityDomain = try values.decode(String.self, forKey: .identityDomain)
        self.cellScopeInternal = try values.decode(CellUsageScope.self, forKey: .cellScope)
        self.persistancy = try values.decode(Persistancy.self, forKey: .persistancy)
        persistedAuthorization.contracts = (try? values.decodeIfPresent([Contract].self, forKey: .contracts)) ?? []
        // Legacy members is output-only. Never trust a second source of membership.
        persistedAuthorization.group = try values.decodeIfPresent(GeneralAuditor.GroupState.self, forKey: .groupInvitations)
        
        persistedAuthorization.factCutoffs = try values.decodeIfPresent([AdmissionFactScope: TimeInterval].self, forKey: .factCutoffs) ?? [:]
        persistedAuthorization.revokedBefore = try values.decodeIfPresent([String: TimeInterval].self, forKey: .revokedBefore) ?? [:]
        if let tmpName = try values.decodeIfPresent(String.self, forKey: .name) {
            name = tmpName
        } else {
            name = String(describing: uuid)
        }
        
    }
    
    open func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(uuid, forKey: .uuid)
        try container.encode(agreementTemplate, forKey: .contractTemplate)
        try container.encode(agreementAdmissionPolicy, forKey: .agreementAdmissionPolicy)
        
        try? container.encode(feedProperties, forKey: .feedProperties)
        try container.encode(identityDomain, forKey: .identityDomain)
        try container.encode(self.owner, forKey: .owner)
        try container.encode(cellScopeInternal, forKey: .cellScope)
        try container.encode(persistancy, forKey: .persistancy)
        let authorization = persistedAuthorizationSnapshot()
        unstoredWithdrawalsLock.withLock { unstoredWithdrawals.didEncode(revision: authorization.revision) }
        try container.encode(authorization.contracts, forKey: .contracts)
        // Legacy output-only storage index, ignored on restore.
        try container.encode(GeneralAuditor.AuthorizationSnapshot.subjects(of: authorization.contracts), forKey: .members)
        try container.encodeIfPresent(authorization.group, forKey: .groupInvitations)
        if !authorization.factCutoffs.isEmpty {
            try container.encode(authorization.factCutoffs, forKey: .factCutoffs)
        }
        try container.encode(authorization.revokedBefore, forKey: .revokedBefore)
        
            }
    
// High level utility functions
    
    // Easy subscribe Dont care about identity used
    public func subscribeToPublisherWithEndpoint(_ endpoint: String, label: String) async throws {
        guard let identity = await CellBase.defaultIdentityVault?.identity(for: endpoint, makeNewIfNotFound: true) else {
            return
        }
        guard let emitCell = try await CellBase.defaultCellResolver?.cellAtEndpoint(endpoint: endpoint, requester: identity) else {
            return
        }
        
        let connectState = try await self.attach(emitter: emitCell, label: label, requester: identity)
        if connectState != .connected {
            CellBase.diagnosticLog(
                "subscribeToPublisherWithEndpoint failed endpoint=\(endpoint) label=\(label)",
                domain: .flow
            )
        }
    }
    
    // Run through connect (maybe add contract) and start Feed (finds appropriate Identity)
    public func instantFeed() async -> AnyPublisher<FlowElement, Error> {
        guard let identity = await CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: true) else {
            return Fail(error: FlowError.noIdentity as Error).eraseToAnyPublisher()
        }
        let state = await admit(context: ConnectContext(source: nil, target: self, identity: identity))
        guard state == .connected || state == .notConnected else {
            // Failure belongs to this caller. Never terminate the shared feed.
            return Fail(error: FlowError.denied as Error).eraseToAnyPublisher()
        }
        return getFeedPublisher()
    }
    
    
// Cell Absorb functions
    
    public func attach(emitter: Emit, label: String, requester: Identity) async throws -> ConnectState {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: label, requestedAccess: "-w--")
        try await requireFlowLifecycleWriteAccess(label: label, requester: requester)
        try await ensureRuntimeReady()
        if let runtimeReadyEmitter = emitter as? CellRuntimeReady {
            try await runtimeReadyEmitter.ensureRuntimeReady()
        }
        let connectContext = ConnectContext(source: self, target: emitter, identity: requester)
        let connectState = await emitter.admit(context: connectContext )
        CellBase.diagnosticLog("attach label=\(label)", domain: .flow)
        let adjustedConnectState =  try await self.consumeConnectResponseForIdentity(connectState: connectState, label: label, identity: requester, emitCell: emitter)
        if adjustedConnectState == .connected, let handler = OwnerAttachExtensionContext.handler {
            await handler(self, emitter, label, requester)
        }
        return adjustedConnectState
    }

    private func requireFlowLifecycleWriteAccess(
        label: String,
        requester: Identity
    ) async throws {
        let decision = await authorizationDecision(
            requestedAccess: "-w--",
            at: label,
            for: requester
        )
        guard decision.allowed else {
            throw CellAuthorizationError.denied(decision)
        }
    }

    public func retryAdmissionSession(id: String, requester: Identity) async throws -> ConnectState {
        let principal = requester.publicIdentitySnapshot()
        guard await proveSigningIdentity(requester, against: principal),
              let (session, target) = await auditor.admissionForRetry(id: id, principal: principal, owner: owner),
              identitiesReferenceSame(principal, requester) else {
            throw FlowError.noResolver
        }
        return try await attach(emitter: target, label: session.label, requester: requester)
    }
    
    
    private struct ContractChallengeIssue {
        let conditionName: String
        let conditionType: String
        let state: ConditionState
        let descriptor: ConnectChallengeDescriptor?

        var reasonCode: String {
            descriptor?.reasonCode ?? "condition_\(state.rawValue)"
        }

        var userMessage: String {
            if let message = descriptor?.userMessage,
               !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return message
            }
            return "Condition '\(conditionName)' is \(state.rawValue)."
        }

        var requiredAction: String {
            descriptor?.requiredAction ?? "review_agreement"
        }

        var canAutoResolve: Bool {
            descriptor?.canAutoResolve ?? false
        }

        var helperCellConfiguration: CellConfiguration? {
            descriptor?.helperCellConfiguration
        }

        var developerHint: String? {
            descriptor?.developerHint
        }

        var hasActionableRemediation: Bool {
            guard let descriptor else {
                return false
            }
            if helperCellConfiguration != nil {
                return true
            }
            let normalizedAction = descriptor.requiredAction.trimmingCharacters(in: .whitespacesAndNewlines)
            if !normalizedAction.isEmpty && normalizedAction != "none" && normalizedAction != "review_agreement" {
                return true
            }
            return false
        }

        func asObject() -> Object {
            var object: Object = [
                "conditionName": .string(conditionName),
                "conditionType": .string(conditionType),
                "state": .string(state.rawValue),
                "reasonCode": .string(reasonCode),
                "userMessage": .string(userMessage),
                "requiredAction": .string(requiredAction),
                "canAutoResolve": .bool(canAutoResolve)
            ]
            if let helperCellConfiguration {
                object["helperCellConfiguration"] = .cellConfiguration(helperCellConfiguration)
            }
            if let developerHint,
               !developerHint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                object["developerHint"] = .string(developerHint)
            }
            return object
        }
    }

    private struct ContractChallengeEvaluation {
        let contractCondition: ContractCondition
        let issues: [ContractChallengeIssue]
    }

    func consumeConnectResponseForIdentity( connectState: ConnectState, label: String, identity: Identity, emitCell: Emit) async throws -> ConnectState {
        var adjustedConnectState = connectState
        switch connectState {
        case .connected:
            await auditor.removeAdmissionSessionForLabel(label)
            await self.addEmitter(emitCell, for: label, requester: identity)
        case .signContract:
            let connectContext = ConnectContext(source: self, target: emitCell, identity: identity)
            let challengeEvaluation = await self.processContractChallenge(context: connectContext , agreementTemplate: emitCell.agreementTemplate)
            if challengeEvaluation.contractCondition == .met {
                guard let requestData = try? JSONEncoder().encode(emitCell.agreementTemplate),
                      let contractRequest = try? JSONDecoder().decode(Agreement.self, from: requestData) else {
                    return .signContract
                }
                let contractState = try await emitCell.addAgreement(contractRequest, for: identity)
                if contractState == .signed {
                    adjustedConnectState = .connected
                    await auditor.removeAdmissionSessionForLabel(label)
                    await self.addEmitter(emitCell, for: label, requester: identity)
                } else if  contractState != .template {
                    adjustedConnectState = .signContract
                    var rejection = FlowElement(title: "Not signed contract", content: .string("rejected"),
                                                properties: FlowElement.Properties(type: .alert, contentType: .string))
                    rejection.topic = "connect.rejected"
                    sendAdmission(rejection, for: identity)
                    
                } else {
                    CellBase.diagnosticLog("connect response returned template agreement state for label=\(label)", domain: .flow)
                }
            } else {
                emitLegacyConsentEvent(context: connectContext, agreementTemplate: emitCell.agreementTemplate, emitCell: emitCell)
                let session = await upsertAdmissionSession(
                    label: label,
                    state: .signContract,
                    identity: identity,
                    emitCell: emitCell,
                    agreementTemplate: emitCell.agreementTemplate,
                    issues: challengeEvaluation.issues
                )
                emitConnectChallenge(
                    state: .signContract,
                    context: connectContext,
                    agreementTemplate: emitCell.agreementTemplate,
                    issues: challengeEvaluation.issues,
                    session: session,
                    emitCell: emitCell
                )
            }
        case .denied:
            let connectContext = ConnectContext(source: self, target: emitCell, identity: identity)
            let deniedIssue = ContractChallengeIssue(
                conditionName: "Connection admission",
                conditionType: "ConnectState.denied",
                state: .unmet,
                descriptor: ConnectChallengeDescriptor(
                    reasonCode: "connect_denied",
                    userMessage: "Tilkoblingen ble avvist av mottakeren.",
                    requiredAction: "request_access",
                    canAutoResolve: false,
                    helperCellConfiguration: nil,
                    developerHint: "Emitter returned .denied from admit(context:)."
                )
            )
            let session = await upsertAdmissionSession(
                label: label,
                state: .denied,
                identity: identity,
                emitCell: emitCell,
                agreementTemplate: emitCell.agreementTemplate,
                issues: [deniedIssue]
            )
            emitConnectChallenge(
                state: .denied,
                context: connectContext,
                agreementTemplate: emitCell.agreementTemplate,
                issues: [deniedIssue],
                session: session,
                emitCell: emitCell
            )
        case .notConnected:
            CellBase.diagnosticLog("connect response remained notConnected for label=\(label)", domain: .flow)
        }
        return adjustedConnectState
    }
    
    private func addEmitter(_ emitter: Emit, for label: String, requester: Identity) async {
        await auditor.connectEmitter(emitter, for: label)
    }
    
    private func processContractChallenge(context: ConnectContext, agreementTemplate: Agreement) async -> ContractChallengeEvaluation {
        var contractCondition = ContractCondition.unresolved
        var issues = [ContractChallengeIssue]()
        let agreement = agreementTemplate
        if context.identity != nil {
            // check if conditions in contract is governed by automatic policies
            if agreement.conditions.count > 0 {
                var allConditionsMet = true
                // A source cannot read the target's facts during preflight. The
                // target checks them in addAgreement after proving the presenter.
                let target = try? await context.target
                for currentCondition in agreement.conditions {
                    if (target as? GeneralCell)?.admissionFactName(currentCondition) != nil { continue }
                    // A bridge has the wire template but no registry. Leave
                    // target reads to addAgreement, except when they depend on
                    // the source UUID. The target has a nil source context.
                    if target is BridgeBase, let lookup = currentCondition as? LookupCondition,
                       lookup.keypath.hasPrefix("target."), !lookup.keypath.contains("$source"),
                       case .bool(true) = lookup.expectedValue { continue }
                    CellBase.diagnosticLog("Evaluating condition \(currentCondition.name)", domain: .flow)
                    let currentConditionState = await currentCondition.isMet(context: context)
                    if  currentConditionState != .met {
                        allConditionsMet = false

                        var descriptor: ConnectChallengeDescriptor?
                        if let challengeProvider = currentCondition as? ConnectChallengeProvidingCondition {
                            descriptor = await challengeProvider.connectChallengeDescriptor(context: context)
                        }
                        if descriptor == nil {
                            descriptor = defaultChallengeDescriptor(for: currentCondition, state: currentConditionState)
                        }
                        issues.append(
                            ContractChallengeIssue(
                                conditionName: currentCondition.name,
                                conditionType: String(describing: type(of: currentCondition)),
                                state: currentConditionState,
                                descriptor: descriptor
                            )
                        )

                        if currentConditionState == .engage,
                           currentCondition is ConditionalEngagement {
                            CellBase.diagnosticLog("Condition \(currentCondition.name) requested engagement", domain: .flow)
                            let conditionalCondition = currentCondition as! ConditionalEngagement
                            // add engagement to feed
                            do {
                                let engagementData = try JSONEncoder().encode(conditionalCondition.engagement)
                                let engagementObject = try JSONDecoder().decode(Object.self, from: engagementData)

                                var conditionalEngagementFlowElement = FlowElement(id: UUID().uuidString, title: conditionalCondition.name, content: .object(engagementObject), properties: FlowElement.Properties(type: .event, contentType: .experienceTemplate))
                                conditionalEngagementFlowElement.topic = "agreement.engagement"

                                sendAdmission(conditionalEngagementFlowElement, for: context.identity)
                            } catch {
                                print("Encoding engagement data (General) failed with error: \(error)")
                            }
                       }
                    }
                }
                if allConditionsMet { // not an very actual way to solve it
                    //
                    contractCondition = .met
                    

                }
                // if not handled automaticly issue a message to Person using app
                //            displayAlert = true
                
                
            } else {
                contractCondition = .met // Maybe it shouldnt be possible with conditionless, but easier to test with
            }
        }
        return ContractChallengeEvaluation(contractCondition: contractCondition, issues: issues)
    }

    private func defaultChallengeDescriptor(for condition: any Condition, state: ConditionState) -> ConnectChallengeDescriptor {
        let normalizedType = String(describing: type(of: condition))
        let message: String
        switch state {
        case .engage:
            message = "Condition '\(condition.name)' requires user action before access can be granted."
        case .unmet:
            message = "Condition '\(condition.name)' is not met."
        case .unresolved:
            message = "Condition '\(condition.name)' could not be resolved automatically."
        case .met:
            message = "Condition '\(condition.name)' is met."
        }
        let helperConfiguration = reviewAgreementHelperConfiguration(
            title: "Agreement review required",
            message: message
        )
        return ConnectChallengeDescriptor(
            reasonCode: "condition_\(state.rawValue)_\(normalizedType)",
            userMessage: message,
            requiredAction: "review_agreement",
            canAutoResolve: false,
            helperCellConfiguration: helperConfiguration,
            developerHint: "Add ConnectChallengeProvidingCondition conformance to provide user guidance and helper tools."
        )
    }

    private func reviewAgreementHelperConfiguration(title: String, message: String) -> CellConfiguration {
        var configuration = CellConfiguration(name: "Agreement Review")
        configuration.description = "Aapner AgreementWorkbench for aa gjennomgaa avtalen og se hva som mangler for opptak."
        configuration.discovery = CellConfigurationDiscovery(
            sourceCellEndpoint: "cell:///AgreementWorkbench",
            sourceCellName: "AgreementWorkbenchCell",
            purpose: "Review unresolved agreement conditions",
            purposeDescription: "Bruk workbench til aa forstaa avtalen, grants og conditions foer du prover admission pa nytt.",
            interests: ["agreement", "access", "conditions", "proofs", "retry"],
            menuSlots: ["upperMid"]
        )
        configuration.addReference(CellReference(endpoint: "cell:///AgreementWorkbench", subscribeFeed: false, label: "agreementWorkbench"))
        configuration.skeleton = .VStack(SkeletonVStack(elements: [
            .Text(SkeletonText(text: title)),
            .Text(SkeletonText(text: message)),
            .Text(SkeletonText(keypath: "agreementWorkbench.state.headline")),
            .Text(SkeletonText(keypath: "agreementWorkbench.state.intro")),
            .Text(SkeletonText(keypath: "agreementWorkbench.state.friendlySummary")),
            .Text(SkeletonText(keypath: "agreementWorkbench.state.saveResult"))
        ]))
        return configuration
    }

    private func upsertAdmissionSession(
        label: String,
        state: ConnectState,
        identity: Identity,
        emitCell: Emit,
        agreementTemplate: Agreement,
        issues: [ContractChallengeIssue]
    ) async -> AdmissionSession {
        let now = Int(Date().timeIntervalSince1970)
        let primaryIssue = issues.first
        if var existing = await auditor.loadAdmissionSessionForLabel(label, subject: identity) {
            existing.refresh(
                targetCellUUID: emitCell.uuid,
                agreementUUID: agreementTemplate.uuid,
                agreementName: agreementTemplate.name,
                connectState: state,
                primaryReasonCode: primaryIssue?.reasonCode,
                requiredAction: primaryIssue?.requiredAction,
                issueCount: issues.count,
                updatedAt: now
            )
            await auditor.storeAdmissionSession(existing, target: emitCell, subject: identity)
            return existing
        }

        let session = AdmissionSession(
            label: label,
            requesterUUID: identity.uuid,
            targetCellUUID: emitCell.uuid,
            agreementUUID: agreementTemplate.uuid,
            agreementName: agreementTemplate.name,
            connectState: state,
            primaryReasonCode: primaryIssue?.reasonCode,
            requiredAction: primaryIssue?.requiredAction,
            issueCount: issues.count,
            createdAt: now
        )
        await auditor.storeAdmissionSession(session, target: emitCell, subject: identity)
        return session
    }

    // Same wire shape, but no live cells, vault, or mutable template references.
    private func challengeContext(_ context: ConnectContext, target: Emit) throws -> ConnectContext {
        let snapshot = ConnectContext(source: self, target: target, identity: context.identity?.publicIdentitySnapshot())
        return try JSONDecoder().decode(ConnectContext.self, from: JSONEncoder().encode(snapshot))
    }

    private func emitLegacyConsentEvent(context: ConnectContext, agreementTemplate: Agreement, emitCell: Emit) {
        guard let context = try? challengeContext(context, target: emitCell),
              let agreementTemplate = try? agreementTemplate.publicDescriptorSnapshot() else { return }
        let contentObject: Object = [
            "state": .string("unmet"),
            "agreement": .agreementPayload(agreementTemplate),
            "context": .connectContext(context)
        ]

        var flowElement = FlowElement(
            id: UUID().uuidString,
            title: "Not resolved",
            content: .object(contentObject),
            properties: FlowElement.Properties(type: .alert, contentType: .object)
        )
        flowElement.origin = emitCell.uuid
        flowElement.topic = "consent"
        sendAdmission(flowElement, for: context.identity)
    }

    private func emitConnectChallenge(
        state: ConnectState,
        context: ConnectContext,
        agreementTemplate: Agreement,
        issues: [ContractChallengeIssue],
        session: AdmissionSession?,
        emitCell: Emit
    ) {
        guard let context = try? challengeContext(context, target: emitCell),
              let agreementTemplate = try? agreementTemplate.publicDescriptorSnapshot() else { return }
        let primaryIssue = issues.first
        let title: String
        switch state {
        case .denied:
            title = "Connection denied"
        case .signContract:
            title = "Contract condition unresolved"
        case .connected:
            title = "Connection challenge"
        case .notConnected:
            title = "Connection unavailable"
        }

        var contentObject: Object = [
            "state": .string(state == .denied ? "denied" : "unmet"),
            "connectState": .connectState(state),
            "agreement": .agreementPayload(agreementTemplate),
            "context": .connectContext(context),
            "issues": .list(issues.map { .object($0.asObject()) }),
            "issueCount": .integer(issues.count)
        ]

        if let session {
            contentObject["sessionId"] = .string(session.id)
            contentObject["session"] = .object(session.asObject())
        }

        if let primaryIssue {
            contentObject["reasonCode"] = .string(primaryIssue.reasonCode)
            contentObject["userMessage"] = .string(primaryIssue.userMessage)
            contentObject["requiredAction"] = .string(primaryIssue.requiredAction)
            contentObject["canAutoResolve"] = .bool(primaryIssue.canAutoResolve)
            if let helper = primaryIssue.helperCellConfiguration {
                contentObject["helperCellConfiguration"] = .cellConfiguration(helper)
            }
            if let developerHint = primaryIssue.developerHint {
                contentObject["developerHint"] = .string(developerHint)
            }
        } else {
            contentObject["reasonCode"] = .string("connect_challenge_unknown")
            contentObject["userMessage"] = .string("Connection challenge could not be resolved.")
            contentObject["requiredAction"] = .string("review_agreement")
            contentObject["canAutoResolve"] = .bool(false)
        }

        var flowElement = FlowElement(
            id: UUID().uuidString,
            title: title,
            content: .object(contentObject),
            properties: FlowElement.Properties(type: .alert, contentType: .object)
        )
        flowElement.origin = emitCell.uuid
        flowElement.topic = "connect.challenge"
        sendAdmission(flowElement, for: context.identity)

#if DEBUG
        let hasActionableIssue = issues.contains(where: { $0.hasActionableRemediation })
        if !hasActionableIssue {
            var warningObject: Object = [
                "state": .string("insufficient_connect_challenge_metadata"),
                "agreement": .agreementPayload(agreementTemplate),
                "context": .connectContext(context),
                "issueCount": .integer(issues.count),
                "message": .string("No actionable remediation data was provided. Add a helper CellConfiguration or explicit requiredAction/userMessage.")
            ]
            if let primaryIssue {
                warningObject["conditionName"] = .string(primaryIssue.conditionName)
                warningObject["conditionType"] = .string(primaryIssue.conditionType)
            }
            var warningEvent = FlowElement(
                id: UUID().uuidString,
                title: "Connect challenge metadata missing",
                content: .object(warningObject),
                properties: FlowElement.Properties(type: .alert, contentType: .object)
            )
            warningEvent.origin = emitCell.uuid
            warningEvent.topic = "developer.warning"
            sendAdmission(warningEvent, for: context.identity)
        }
#endif
    }
    
    // change to absorb flow
    public func absorbFlow(label: String, requester: Identity) async throws {  
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: label, requestedAccess: "-w--")
        try await requireFlowLifecycleWriteAccess(label: label, requester: requester)
        try await ensureRuntimeReady()
        switch await auditor.beginFlowSubscription(for: label) {
        case .ready(let subscriptionID, let emitCell, let subscriptionFlight):
            do {
                if let runtimeReadyEmitter = emitCell as? CellRuntimeReady {
                    try await runtimeReadyEmitter.ensureRuntimeReady()
                }
                guard await auditor.isFlowSubscriptionCurrent(
                    label: label,
                    id: subscriptionID,
                    emitterUUID: emitCell.uuid
                ) else {
                    throw CancellationError()
                }
                let subscribeFeedPublisher = try await emitCell.flow(requester: requester)
                guard await auditor.isFlowSubscriptionCurrent(
                    label: label,
                    id: subscriptionID,
                    emitterUUID: emitCell.uuid
                ) else {
                    throw CancellationError()
                }
                let (eventStream, eventContinuation) = AsyncStream.makeStream(
                    of: FlowSubscriptionEvent.self,
                    bufferingPolicy: .bufferingOldest(GeneralCell.flowEventBufferLimit)
                )
                let overflowState = FlowBufferOverflowState()
                let subscriptionAuditor = auditor
                let subscriptionIntercepts = intercepts
                let subscriptionFeedPublisher = feedPublisher
                let subscriptionOriginSigning = originSigning
                let subscriptionCellUUID = uuid
                let emitterUUID = emitCell.uuid
                let eventProcessor = Task { [weak subscriptionAuditor] in
                    do {
                        try await subscriptionFlight.wait()
                    } catch {
                        return
                    }
                    for await event in eventStream {
                        guard Task.isCancelled == false,
                              overflowState.didOverflow() == false else {
                            return
                        }
                        switch event {
                        case .value(let flowElement):
                            guard !GeneralCell.admissionTopics.contains(flowElement.topic) else { continue }
                            let transformedFlowElement: FlowElement?
                            if let topicHandler = await subscriptionIntercepts.resolveFeedIntercept(
                                topic: flowElement.topic
                            ) {
                                if flowElement.hops >= GeneralCell.maximumFlowElementHops {
                                    CellBase.diagnosticLog(
                                        "flow_hop_limit_exceeded topic=\(flowElement.topic) label=\(label) hops=\(flowElement.hops)",
                                        domain: .flow)
                                    continue
                                }
                                var forwarded = flowElement
                                forwarded.hops = flowElement.hops + 1
                                transformedFlowElement = await topicHandler(forwarded, label, requester)
                            } else if let intercept = await subscriptionIntercepts.loadFeedIntercept() {
                                transformedFlowElement = await intercept(flowElement, requester)
                            } else {
                                transformedFlowElement = flowElement
                            }
                            guard overflowState.didOverflow() == false else {
                                return
                            }
                            guard var transformedFlowElement else { continue }
                            // Unchanged elements keep their proof through other
                            // cells. A cell that changes one becomes its origin.
                            subscriptionOriginSigning.takeOverIfChanged(
                                &transformedFlowElement, from: flowElement, cellUUID: subscriptionCellUUID)
                            guard let forwardReservation = await GeneralCell.reserveFlowElementForward(
                                auditor: subscriptionAuditor,
                                label: label,
                                id: subscriptionID,
                                emitterUUID: emitterUUID,
                                overflowState: overflowState
                            ) else {
                                return
                            }
                            if forwardReservation.shouldDeliver() {
                                let delivery = FlowDeliveryFlight(valid: { forwardReservation.shouldDeliver() })
                                FlowDeliveryFlight.$current.withValue(delivery) {
                                    subscriptionFeedPublisher.send(.ordinary(transformedFlowElement))
                                }
                                delivery.finishScheduling()
                                await delivery.wait()
                            }
                            forwardReservation.finish()
                        case .completion:
                            guard let subscriptionAuditor else { return }
                            await subscriptionAuditor.completeFlowSubscription(
                                for: label,
                                id: subscriptionID,
                                emitterUUID: emitterUUID
                            )
                            return
                        }
                    }
                }
                let handleBufferOverflow: @Sendable () -> Void = { [weak subscriptionAuditor] in
                    guard overflowState.markOverflow() else { return }
                    eventContinuation.finish()
                    CellBase.diagnosticLog(
                        "flow event buffer overflow label=\(label) limit=\(GeneralCell.flowEventBufferLimit)",
                        domain: .flow
                    )
                    Task { [weak subscriptionAuditor] in
                        await subscriptionAuditor?.invalidateFlowSubscriptionAfterOverflow(
                            label: label,
                            id: subscriptionID,
                            emitterUUID: emitterUUID
                        )
                    }
                }
                let feedCancellable = subscribeFeedPublisher
                    .sink(receiveCompletion: { completion in
                        CellBase.diagnosticLog("feed completion label=\(label) completion=\(completion)", domain: .flow)
                        if case .dropped = eventContinuation.yield(.completion) {
                            handleBufferOverflow()
                        } else {
                            eventContinuation.finish()
                        }
                    }, receiveValue: { flowElement in
                        if case .dropped = eventContinuation.yield(.value(flowElement)) {
                            handleBufferOverflow()
                        }
                    })
                let installed = await auditor.installFlowSubscription(
                    for: label,
                    id: subscriptionID,
                    emitterUUID: emitCell.uuid,
                    subscribedFeed: subscribeFeedPublisher,
                    feedCancellable: feedCancellable,
                    eventProcessor: eventProcessor,
                    eventContinuation: eventContinuation,
                    overflowState: overflowState
                )
                guard installed else {
                    try await subscriptionFlight.wait()
                    throw CancellationError()
                }
            } catch {
                await auditor.cancelFlowSubscription(
                    for: label,
                    pendingID: subscriptionID,
                    pendingError: error
                )
                try await subscriptionFlight.wait()
                throw error
            }
        case .pending(let subscriptionFlight):
            pendingFlowSubscriptionObservedForTesting?()
            try await subscriptionFlight.wait()
        case .active:
            CellBase.diagnosticLog("feed already active for label=\(label)", domain: .flow)
        case .noEmitter:
            CellBase.diagnosticLog("No emitter for label=\(label)", domain: .flow)
            throw GeneralCellErrors.noPublisherForLabel
        }
    }

    private static func reserveFlowElementForward(
        auditor: GeneralAuditor?,
        label: String,
        id: String,
        emitterUUID: String,
        overflowState: FlowBufferOverflowState
    ) async -> FlowForwardReservation? {
        guard let auditor else { return nil }
        return await auditor.reserveFlowElementForwardIfCurrent(
            label: label,
            id: id,
            emitterUUID: emitterUUID,
            overflowState: overflowState
        )
    }
   
    private func handleFeedEvent(eventDescriptionValue: FlowElementValueType, requester: Identity) async -> FlowElement? {
        do {
            if case let .object(descriptionObject) = eventDescriptionValue,
                let type = try descriptionObject["type"]?.stringValue(),
               let publisherUuid = try descriptionObject["uuid"]?.stringValue() {
                if type == "closing", // use switch later
                    let activeLabel = await auditor.connectedLabel(for: publisherUuid) {
                        detach(label: activeLabel, requester: requester)
                    }
                
            }
        } catch {
            print("handling event faiuled with error: \(error)")
        }
        return nil
    }
    
    private func handleFeedAlert(alertDescriptionValue: FlowElementValueType, requester: Identity) async -> FlowElement? {
        
        return nil
    }
    
    /// Raw process-local producer access for trusted runtime composition only.
    /// Admission events are excluded. Ordinary events bypass authorization and
    /// revocation. External adapters and user sessions must use flow(requester:)
    /// and retain that publisher's errors.
    public func getFeedPublisher() -> AnyPublisher<FlowElement, Error> {
        feedPublisher.compactMap { publication -> FlowElement? in
            guard case let .ordinary(element) = publication,
                  !GeneralCell.admissionTopics.contains(element.topic) else { return nil }
            return element
        }.eraseToAnyPublisher()
    }
    
    
    open func flow(requester: Identity) async throws  -> AnyPublisher<FlowElement, Error> {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: "feed", requestedAccess: "r---")
        try await ensureRuntimeReady()
        // A new agreement must not revive an old publisher while removal is
        // awaiting its Flow revalidation. Capture only this key's boundaries.
        let boundary = groupFeedBoundary(for: requester)
        if await validateAccess("r---", at: "feed", for: requester) {
            CellBase.defaultCellResolver?.logAction(context: ConnectContext(source: nil, target: self, identity: requester), action: "feed", param: "nil")
            // A public feed grant alone cannot establish a private recipient.
            let principal = requester.publicIdentitySnapshot()
            let proven = await proveSigningIdentity(requester, against: principal)
            let upstream = feedPublisher.compactMap { [weak self] publication -> FlowElement? in
                switch publication {
                case let .ordinary(element):
                    return GeneralCell.admissionTopics.contains(element.topic) ? nil : element
                case let .admission(element, subject):
                    guard let self, proven, self.identitiesReferenceSame(principal, requester),
                          subject.matches(principal) || self.identitiesReferenceSame(self.owner, principal)
                    else { return nil }
                    return element
                }
            }
            return feedAuthorizations.publisher(
                upstream: upstream.eraseToAnyPublisher(),
                subjectUUID: principal.uuid,
                signingKeyFingerprint: principal.signingPublicKeyFingerprint,
                authorize: { [weak self] in
                    guard let self else { return false }
                    guard await self.validateAccess("r---", at: "feed", for: requester) else { return false }
                    // An ordinary public grant may survive loss of the vault.
                    // A publisher carrying private events must not.
                    guard proven else { return true }
                    guard self.identitiesReferenceSame(principal, requester) else { return false }
                    guard await self.proveSigningIdentity(requester, against: principal) else { return false }
                    return boundary == self.groupFeedBoundary(for: principal)
                }
            )
        }
        throw StreamState.denied
    }
    
    open func admit(context: ConnectContext) async -> ConnectState {
        do {
            if let requester = context.identity {
                try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: "admit", requestedAccess: "r---")
            }
            try await ensureRuntimeReady()
        } catch is CellAuthorizationError {
            return .denied
        } catch {
            CellBase.diagnosticLog(
                "Runtime binding preparation failed before admission: \(error)",
                domain: .lifecycle
            )
            return .denied
        }
//        let connectStatePublisher = PassthroughSubject<ConnectState, Error>()
        var connectState = ConnectState.notConnected
       if let identity = context.identity {
               let identityState = await self.determineIdentityState(identity: identity)
               
               switch identityState {
               case .owner:
                   connectState = .connected
                   
               case .member:
                   connectState = .connected
               case .other:
                   connectState = .signContract
               }
               
               
       } else {
           print("No identity to determine state for!")
       }
        CellBase.defaultCellResolver?.logAction(context: context, action: "connect", param: "admission")
        
       return connectState
    }
    
    
    public func close(requester: Identity) {
        //opportunity to do some decrementing connected count - and following cleanup
        CellBase.diagnosticLog("Closing GeneralCell \(self.uuid)", domain: .lifecycle)
        
    }
    
    /// Cell-specific descriptor policy for locally signed contracts. The live
    /// identity still performs key proof and signing; the default preserves behavior.
    open func localContractIdentityDescriptor(_ identity: Identity) -> Identity { identity }

    public func addAgreement(_ agreement: Agreement, for identity: Identity) async -> AgreementState {
        await addAgreement(agreement, for: identity, authorizedBy: identity)
    }

    public func addAgreement(
        _ agreement: Agreement,
        for identity: Identity,
        authorizedBy authority: Identity
    ) async -> AgreementState {
        do {
            try await rejectForeignOwnerKeyBeforeReadiness(identity, keypath: "agreement", requestedAccess: "-w--")
            try await rejectForeignOwnerKeyBeforeReadiness(authority, keypath: "agreement", requestedAccess: "-w--")
        } catch {
            return .rejected
        }
        do {
            try await ensureRuntimeReady()
        } catch {
            await recordContractRejected(
                identity: identity,
                reasonCode: "runtime_bindings_unavailable",
                message: "Contract admission requires initialized runtime bindings."
            )
            return .rejected
        }
        let context = ConnectContext(source: nil, target: self, identity: identity)
        let principal = identity.publicIdentitySnapshot()
        let initial = persistedAuthorizationSnapshot()
        let hasFacts = agreement.conditions.contains { admissionFactName($0) != nil }
        let proven = hasFacts ? await proveSigningIdentity(identity, against: principal)
                              : await checkIdentityOrigin(identity, against: principal)
        guard proven else {
            await recordContractRejected(
                identity: identity,
                reasonCode: "contract_requester_proof_required",
                message: "Contract admission requires proof of the requester's signing key."
            )
            return .rejected
        }
        let authorityReferencesOwner = identitiesReferenceSame(owner, authority)
        let ownerAuthorized = authorityReferencesOwner
            ? await checkIdentityOrigin(authority, against: owner)
            : false
        guard let (contractAgreement, version) = agreementDerivedFromTemplate(
            request: agreement,
            subject: principal
        ), admissionUnchanged(version, for: principal, since: initial),
           hasFacts || !contractAgreement.conditions.contains(where: { admissionFactName($0) != nil }) else {
            await recordContractRejected(
                identity: identity,
                reasonCode: "contract_request_outside_template",
                message: "Requested contract did not match the cell's current agreement template."
            )
            return .rejected
        }

        guard admissionPolicyAllows(
            contractAgreement,
            policy: version.policy,
            ownerAuthorized: ownerAuthorized
        ) else {
            await recordContractRejected(
                identity: identity,
                reasonCode: "contract_owner_approval_or_proof_required",
                message: "Contract admission requires explicit owner approval or an authorization-enforcing publication policy."
            )
            return .rejected
        }

        let renewal = await renewalEvidence(for: principal, in: initial)
        let result = await evaluateAuthorizationConditions(
            contractAgreement.conditions, context: context, provenIdentity: principal, version: version, renewing: renewal != nil
        )
        if result == .met {
            do {
                let preferredSigningOwner = ownerAuthorized ? authority : owner
                guard let signingOwner = await contractSigningOwner(preferredOwner: preferredSigningOwner) else {
                    throw IdentityVaultError.wrongVault
                }
                contractAgreement.owner = localContractIdentityDescriptor(signingOwner)
                let memberDescriptor = localContractIdentityDescriptor(identity)
                contractAgreement.signatories = [contractAgreement.owner, memberDescriptor]
                let beforeSigning = await installedAuthorizationSnapshot()
                let clock = authorizationClock().timeIntervalSince1970
                // A fresh local owner signature can re-admit after removal even
                // when the injected clock has not advanced. Old signatures still
                // fail the cutoff, including at the final actor transaction.
                let cutoff = AdmissionFactScope.scopes(contractAgreement, for: principal)
                    .compactMap { beforeSigning.factCutoffs[$0] }.max()
                let issuedAt = max(clock, beforeSigning.cutoff(for: principal).nextUp,
                                   cutoff?.nextUp ?? -.infinity)
                // Moving issuedAt beyond a revocation cutoff must not move the
                // requested expiration deadline as well. Agreement durations are
                // whole seconds, so round the consumed window up conservatively.
                if issuedAt > clock {
                    let consumed = ceil(issuedAt - clock)
                    guard consumed < Double(contractAgreement.duration) else {
                        await recordContractRejected(identity: identity,
                            reasonCode: "contract_duration_consumed_by_cutoff",
                            message: "Requested duration does not extend beyond the revocation cutoff.")
                        return .rejected
                    }
                    contractAgreement.duration -= Int(consumed)
                }
                var contract = try await Contract.signed(
                    agreement: contractAgreement,
                    issuer: signingOwner,
                    subject: memberDescriptor,
                    domain: identityDomain,
                    issuedAt: Date(timeIntervalSince1970: issuedAt),
                    targetCellUUID: beforeSigning.group == nil ? nil : uuid
                )
                if contractAgreement.conditions.contains(where: { admissionFactName($0) != nil }),
                   !contract.subject.referencesSameSigningIdentity(as: principal) {
                    throw ContractError.signingFailed
                }
                contract.issuer = localContractIdentityDescriptor(contract.issuer)
                guard let authorization = await installIfCurrent(
                    contract, member: memberDescriptor, version: version, renewal: renewal, on: auditor
                ) else {
                    await recordContractRejected(identity: identity, reasonCode: "contract_template_changed",
                        message: "The admission template changed during evaluation.")
                    return .rejected
                }
                guard authorization.contracts.contains(where: { $0.uuid == contract.uuid }) else {
                    await recordContractRejected(identity: identity,
                        reasonCode: "contract_installation_revoked", message: "Admission was revoked while signing.")
                    return .rejected
                }
                return .signed
            } catch {
                CellBase.diagnosticLog("Signing contract failed: \(error)", domain: .contracts)
                await recordContractRejected(
                    identity: identity,
                    reasonCode: "contract_signing_failed",
                    message: "Contract signing failed."
                )
                return .rejected
            }
        } else {
            await recordContractRejected(
                identity: identity,
                reasonCode: "contract_conditions_unmet",
                message: "Contract conditions were not met."
            )
            return .rejected
        }
    }

    /// Installs an owner-signed, cell-bound Contract presented by its proven subject.
    /// The host needs only the owner's public identity. No owner signing proxy is used.
    open func acceptExternallySignedAgreement(
        _ presented: Contract,
        for identity: Identity
    ) async -> AgreementState {
        // Freeze the contract references; retain the presenter only for live key proof.
        let principal = identity.publicIdentitySnapshot()
        guard !CellBase.debugValidateAccessForEverything,
              let bytes = try? JSONEncoder().encode(presented),
              let contract = try? JSONDecoder().decode(Contract.self, from: bytes) else {
            await recordContractRejected(identity: principal, reasonCode: "external_invalid_snapshot_or_debug", message: "External owner-signed admission was rejected.")
            return .rejected
        }
        do {
            try await ensureRuntimeReady()
        } catch {
            await recordContractRejected(identity: principal, reasonCode: "external_runtime_unavailable", message: "External owner-signed admission was rejected.")
            return .rejected
        }
        let initial = persistedAuthorizationSnapshot()
        guard await proveSigningIdentity(identity, against: principal),
              persistedAuthorizationSnapshot().permits(contract),
              contract.signaturePurpose == "haven.contract.admission.v2",
              contract.issuedAt <= authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
              contract.targetCellUUID == uuid,
              await contract.verifyAuthorizationBinding(
                expectedIssuer: owner,
                expectedSubject: principal,
                expectedDomain: identityDomain,
                now: authorizationClock()
              ) else {
            await recordContractRejected(identity: principal, reasonCode: "external_binding_or_proof_invalid", message: "External owner-signed admission was rejected.")
            return .rejected
        }
        // Reuse the exact local-admission template check without rewriting signed bytes.
        guard let request = try? contract.agreement.publicDescriptorSnapshot() else {
            await recordContractRejected(identity: principal, reasonCode: "external_invalid_agreement_snapshot", message: "External owner-signed admission was rejected.")
            return .rejected
        }
        request.state = .template
        guard let (_, version) = agreementDerivedFromTemplate(request: request, subject: principal),
              admissionUnchanged(version, for: principal, since: initial) else {
            await recordContractRejected(identity: principal, reasonCode: "external_template_mismatch", message: "External owner-signed admission was rejected.")
            return .rejected
        }
        // The live presenter proved control against the signed subject above.
        // Keep the public snapshot in the context, without attaching a vault.
        let renewal = await renewalEvidence(for: principal, in: initial)
        let result = await evaluateAuthorizationConditions(
            contract.agreement.conditions,
            context: ConnectContext(source: nil, target: self, identity: principal),
            provenIdentity: contract.subject, version: version, renewing: renewal != nil
        )
        guard contract.targetCellUUID == uuid,
              contract.issuedAt <= authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
              persistedAuthorizationSnapshot().permits(contract),
              result == .met,
              contract.temporalStatus(now: authorizationClock()) == .active else {
            await recordContractRejected(identity: principal, reasonCode: "external_conditions_expiry_or_revocation", message: "External owner-signed admission was rejected.")
            return .rejected
        }
        guard let authorization = await installIfCurrent(
            contract, member: contract.subject.publicIdentitySnapshot(), version: version, renewal: renewal, on: auditor
        ) else {
            await recordContractRejected(identity: principal, reasonCode: "external_template_mismatch",
                message: "The admission template changed during evaluation.")
            return .rejected
        }
        guard authorization.contracts.contains(where: { $0.uuid == contract.uuid }) else {
            await recordContractRejected(identity: principal, reasonCode: "external_install_rejected", message: "External admission lost to revocation or a newer contract.")
            return .rejected
        }
        return .signed
    }

    /// `Emit` entry point (local or bridged). The owner signature is the
    /// authority; the requester only delivers it, so this forwards unchanged.
    public func acceptExternallySignedRevocation(_ presented: ContractRevocation, requester: Identity) async -> Bool {
        _ = requester
        return await acceptExternallySignedRevocation(presented)
    }

    /// Applies a cell-bound owner signature without requiring an owner key on the host.
    /// False also when the access has ended but could not be stored; presenting
    /// the same revocation again then retries the write.
    open func acceptExternallySignedRevocation(_ presented: ContractRevocation) async -> Bool {
        guard !CellBase.debugValidateAccessForEverything,
              let data = try? JSONEncoder().encode(presented),
              let revocation = try? JSONDecoder().decode(ContractRevocation.self, from: data),
              revocation.cellUUID == uuid, revocation.domain == identityDomain,
              revocation.issuedAt <= authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
              revocation.verify(owner: owner) else { return false }
        let current = await installedAuthorizationSnapshot()
        let withdrawal = UnstoredWithdrawals.Withdrawal.contract(revocation.contractUUID)
        if isUnstored(withdrawal) {
            return (try? await storeWithdrawnAccess(withdrawal)) != nil
        }
        guard revocation.issuedAt > (current.revokedBefore[revocation.subjectUUID] ?? -.infinity),
              current.contracts.contains(where: {
                  $0.uuid == revocation.contractUUID && $0.agreement.uuid == revocation.agreementUUID &&
                  $0.subject.uuid == revocation.subjectUUID && $0.issuedAt <= revocation.issuedAt
              }) else { return false }
        guard let snapshot = await auditor.applyRevocation(revocation,
            cutoff: authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
            restoring: persistedAuthorizationSnapshot()) else { return false }
        admissionTemplateLock.withLock {
            applyPersistedAuthorizationSnapshot(snapshot)
            noteUnstored(withdrawal, revision: snapshot.revision)
            if snapshot.group != nil, persistedAuthorizationSnapshot().revision == snapshot.revision {
                didWithdrawGroupAccess(uuid: revocation.subjectUUID, fingerprint: nil, invitationID: nil)
            }
        }
        await feedAuthorizations.revalidate(subjectUUID: revocation.subjectUUID)
        await didChangeAuthorizationMembership()
        return (try? await storeWithdrawnAccess(withdrawal)) != nil
    }

    /// Keypaths a requester who is not the owner may contract for without the
    /// owner's approval, each with the exact permission allowed (the eight-letter
    /// `fullPermissionString`, e.g. `"rw------"`). Empty by default, so nothing
    /// changes for cells that do not override it. Every requested grant must be
    /// listed with exactly that permission; one grant outside the list sends the
    /// whole request back to `agreementAdmissionPolicy`. Use it only for an entry
    /// point whose own operation proves the caller, such as an invitation bound
    /// to one identity.
    open var agreementAdmissionOpenGrants: [String: String] { [:] }

    // Legacy Chat kept Agreement's initial grant until the owner explicitly
    // selected conditions, including an empty list. Invitation groups also replace this default.
    var replacesDefaultGrantOnAdmissionSelection: Bool { false }

    private func admissionPolicyAllows(
        _ agreement: Agreement,
        policy: AgreementAdmissionPolicy,
        ownerAuthorized: Bool
    ) -> Bool {
        if ownerAuthorized {
            return true
        }
        let openGrants = agreementAdmissionOpenGrants
        if !openGrants.isEmpty, !agreement.grants.isEmpty,
           agreement.grants.allSatisfy({ openGrants[$0.keypath] == $0.permission.fullPermissionString }) {
            return true
        }
        switch policy {
        case .ownerApprovalRequired:
            return false
        case .automaticWhenConditionsMet:
            return agreement.conditions.contains(where: isAuthorizationEnforcingCondition)
        case .ownerPublishedRead:
            return agreement.grants.allSatisfy { $0.permission.fullPermissionString == "r-------" }
        }
    }

    func isAuthorizationEnforcingCondition(_ condition: any Condition) -> Bool {
        if let proved = condition as? ProvedClaimCondition {
            let credentialType = proved.requiredCredentialType?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let claimPath = proved.subjectClaimPath?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            // Automatic admission requires an explicit credential type and an
            // exact subject claim comparison. A generic trusted signature is
            // not authorization for an unrelated statement.
            return credentialType.isEmpty == false && claimPath.isEmpty == false
        }
        if let lookup = condition as? LookupCondition {
            let keypath = lookup.keypath.trimmingCharacters(in: .whitespacesAndNewlines)
            return keypath.hasPrefix("target.") || keypath.hasPrefix("resolve.")
        }
        return false
    }

    private struct AdmissionVersion: Equatable {
        let selection: UInt64
        let template: UInt64
        let policy: AgreementAdmissionPolicy
        let lapses: [AdmissionFactScope: UInt64]
        let invitationID: String?
        let cutoff: TimeInterval
    }

    // Capture the snapshot before the proof but consult its invitation only
    // after proof. Removal plus reinvitation cannot rescue a suspended request.
    private func admissionUnchanged(_ version: AdmissionVersion, for subject: Identity,
                                    since initial: GeneralAuditor.AuthorizationSnapshot) -> Bool {
        initial.group == nil || (version.invitationID == groupInvitation(for: subject, in: initial)?.id &&
                                 version.cutoff == initial.cutoff(for: subject))
    }

    // Both locks are synchronous and always acquired in the same order.
    private func withAdmissionVersion<T>(for subject: Identity, _ body: (AdmissionVersion) -> T) -> T {
        admissionTemplateLock.withLock {
            storedTemplate.withRevision { revision in
                let scopes = AdmissionFactScope.scopes(storedTemplate, for: subject)
                let lapses = scopes.reduce(into: [AdmissionFactScope: UInt64]()) {
                    $0[$1] = lapseRevisions[$1] ?? 0
                }
                let snapshot = persistedAuthorizationSnapshot()
                return body(AdmissionVersion(selection: admissionSelectionRevision, template: revision,
                                             policy: storedAdmissionPolicy, lapses: lapses,
                                             invitationID: groupInvitation(for: subject, in: snapshot)?.id,
                                             cutoff: snapshot.cutoff(for: subject)))
            }
        }
    }

    private func matchesAdmissionTemplate(_ agreement: Agreement) -> Bool {
        (persistedAuthorizationSnapshot().group == nil || !agreement.conditions.isEmpty) &&
            agreement.duration > 0 &&
            agreement.duration <= agreementTemplate.duration &&
            TimeInterval(agreement.duration) <= Contract.maximumDuration &&
            !agreement.grants.isEmpty &&
            agreement.grants.allSatisfy { agreementTemplate.checkGrant(requestedGrant: $0) } &&
            agreement.authorizationPolicyBinding == agreementTemplate.authorizationPolicyBinding &&
            conditionsMatchTemplate(agreement.conditions, agreementTemplate.conditions)
    }

    private func agreementDerivedFromTemplate(
        request: Agreement,
        subject: Identity
    ) -> (Agreement, AdmissionVersion)? {
        withAdmissionVersion(for: subject) { version in
            guard identitiesReferenceSame(request.owner, owner),
                  request.state == .template,
                  matchesAdmissionTemplate(request) else {
                return nil
            }

            let derived = Agreement(owner: owner)
            derived.uuid = UUID().uuidString
            derived.name = agreementTemplate.name
            derived.state = .signed
            derived.owner = owner
            derived.signatories = [owner, subject]
            derived.conditions = agreementTemplate.conditions
            derived.grants = request.grants
            derived.authorizationPolicyBinding = agreementTemplate.authorizationPolicyBinding
            derived.duration = request.duration
            return (derived, version)
        }
    }

    // History can waive only the entry deadline. It never authorizes access
    // or replaces the new template, presenter proof or owner signature.
    private func renewalEvidence(for subject: Identity, in snapshot: GeneralAuditor.AuthorizationSnapshot) async -> Data? {
        guard groupInvitation(for: subject, in: snapshot) != nil else { return nil }
        for prior in snapshot.contracts where prior.targetCellUUID == uuid &&
            prior.subject.referencesSameSigningIdentity(as: subject) && snapshot.permits(prior) {
            guard prior.temporalStatus(now: authorizationClock()) != .notYetValid,
                  await prior.verifyHistoricalBinding(expectedIssuer: owner, expectedSubject: subject,
                                                      expectedDomain: identityDomain) else { continue }
            return try? prior.signedContentDigest()
        }
        return nil
    }

    // Hop to the auditor before taking the lock. No suspension between comparing
    // the evaluated template and installation, even if selection changed back.
    private func installIfCurrent(
        _ contract: Contract, member: Identity, version: AdmissionVersion, renewal: Data?,
        on auditor: isolated GeneralAuditor
    ) -> GeneralAuditor.AuthorizationSnapshot? {
        withAdmissionVersion(for: contract.subject) { current in
            guard version == current, matchesAdmissionTemplate(contract.agreement) else { return nil }
            let installed = persistedAuthorizationSnapshot()
            var superseded: Data?
            if installed.group != nil,
               contract.agreement.conditions.contains(where: { condition in
                   isGroupInvitationCondition(condition) ||
                       (condition as? LookupCondition).map { legacyInvitationPaths.contains($0.keypath) } == true
               }) {
                guard let invitation = groupInvitation(for: contract.subject, in: installed) else { return nil }
                if let renewal {
                    guard let prior = installed.contracts.first(where: {
                        $0.targetCellUUID == uuid && $0.subject.referencesSameSigningIdentity(as: contract.subject) &&
                            installed.permits($0) && (try? $0.signedContentDigest()) == renewal
                    }) else { return nil }
                    if !matchesAdmissionTemplate(prior.agreement) { superseded = renewal }
                } else if !invitation.permitsAdmission(at: authorizationClock()) {
                    return nil
                }
            }
            let snapshot = auditor.installAuthorization(
                contract: contract, member: member, restoring: installed, supersededByTemplateChange: superseded
            )
            applyPersistedAuthorizationSnapshot(snapshot)
            return snapshot
        }
    }

    private func conditionsMatchTemplate(
        _ requested: [any Condition],
        _ template: [any Condition]
    ) -> Bool {
        if requested.isEmpty && template.isEmpty {
            return true
        }
        guard requested.count == template.count,
              let requestedData = canonicalConditionPolicyData(requested),
              let templateData = canonicalConditionPolicyData(template) else {
            return false
        }
        return requestedData == templateData
    }

    private func canonicalConditionPolicyData(_ conditions: [any Condition]) -> Data? {
        let policy = Agreement(owner: owner)
        policy.uuid = "condition-policy"
        policy.name = "condition-policy"
        policy.state = .template
        policy.owner = owner
        policy.signatories = []
        policy.conditions = conditions
        policy.grants = []
        policy.duration = 1
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let encoded = try? encoder.encode(policy),
              var json = try? JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              var typedConditions = json["conditions"] as? [[String: Any]] else {
            return nil
        }
        for index in typedConditions.indices {
            guard var condition = typedConditions[index]["condition"] as? [String: Any] else {
                continue
            }
            condition.removeValue(forKey: "uuid")
            if var grant = condition["grant"] as? [String: Any] {
                grant.removeValue(forKey: "uuid")
                if var permission = grant["permission"] as? [String: Any] {
                    permission.removeValue(forKey: "uuid")
                    grant["permission"] = permission
                }
                condition["grant"] = grant
            }
            typedConditions[index]["condition"] = condition
        }
        json["conditions"] = typedConditions
        return try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
    }

    private func contractSigningOwner(preferredOwner: Identity) async -> Identity? {
        if identitiesReferenceSame(owner, preferredOwner),
           await checkIdentityOrigin(preferredOwner, against: owner) {
            return preferredOwner
        }
        if await checkIdentityOrigin(owner, against: owner) {
            return owner
        }
        if let restoredOwner = await locallyRestoredOwner(),
           await checkIdentityOrigin(restoredOwner, against: owner) {
            return restoredOwner
        }
        return nil
    }

    private func locallyRestoredOwner() async -> Identity? {
        let candidateVaults = [owner.identityVault, CellBase.defaultIdentityVault].compactMap { $0 }
        for vault in candidateVaults {
            guard let candidate = await vault.identity(forUUID: owner.uuid),
                  identitiesReferenceSame(owner, candidate),
                  await vault.identityExistInVault(candidate) else {
                continue
            }
            return candidate
        }
        return nil
    }

    private func recordContractRejected(
        identity: Identity,
        reasonCode: String,
        message: String
    ) async {
        // The security sink is process-wide. A failed proof and a false or
        // unavailable lookup must not disclose different admission outcomes.
        let privateDenial: Bool
        switch reasonCode {
        case "contract_requester_proof_required", "contract_conditions_unmet":
            privateDenial = agreementTemplate.conditions.contains {
                ($0 as? LookupCondition)?.keypath.hasPrefix("target.") == true
            }
        case "external_binding_or_proof_invalid", "external_conditions_expiry_or_revocation":
            privateDenial = true
        default:
            privateDenial = false
        }
        await CellBase.recordSecurityEvent(
            CellSecurityEvent(
                kind: .contractRejected,
                severity: .medium,
                resource: CellSecurityResource(
                    kind: "cell",
                    identifier: uuid,
                    action: "addAgreement"
                ),
                requester: CellSecurityActor(
                    identityUUID: identity.uuid,
                    signingKeyFingerprint: identity.signingPublicKeyFingerprint,
                    domain: identityDomain
                ),
                reasonCode: privateDenial ? "contract_admission_rejected" : reasonCode,
                userMessage: privateDenial ? "Contract admission was rejected." : message,
                requiredAction: "review_agreement_or_present_required_proof",
                canAutoResolve: false
            )
        )
    }
    
    public typealias AdmissionFactLapseReporter = (_ name: String, _ subject: Identity, _ handle: AdmissionFactHandle) -> Void

    /// Mutate the source and report each transition to false inside this
    /// synchronous closure. Use it also for returns to true. The reporter cannot
    /// escape, and installation cannot interleave with observation or removal.
    /// A transient lapse not reported here may go unseen between evaluations.
    public final func withAdmissionFactChanges<T>(
        _ change: (AdmissionFactLapseReporter) -> T
    ) async -> T {
        let (result, affected) = await applyFactChanges(change, on: auditor)
        if !affected.isEmpty {
            await didChangeAuthorizationMembership()
            await feedAuthorizations.revalidate(lapsedSubjects: affected)
        }
        return result
    }

    /// Read synchronous source state consistently with withAdmissionFactChanges.
    public final func readAdmissionFactState<T>(_ read: () throws -> T) rethrows -> T {
        try admissionTemplateLock.withLock(read)
    }

    private func applyFactChanges<T>(
        _ change: (AdmissionFactLapseReporter) -> T, on auditor: isolated GeneralAuditor
    ) -> (T, Set<FeedAuthorizationRegistry.Subject>) {
        admissionTemplateLock.withLock {
            var affected = Set<FeedAuthorizationRegistry.Subject>()
            let result = change { name, identity, handle in
                guard admissionHandles[name] === handle,
                      let scope = AdmissionFactScope(identity, path: handle.condition.keypath) else { return }
                let revision = lapseRevisions[scope] ?? 0
                guard let observed = auditor.observedContract(requiring: scope, restoring: persistedAuthorizationSnapshot()) else {
                    // Invalidate even the first, still unsigned admission.
                    lapseRevisions[scope] = revision + 1
                    return
                }
                if let snapshot = endAgreements(requiring: scope, observed: observed, revision: revision, on: auditor) {
                    applyPersistedAuthorizationSnapshot(snapshot)
                    affected.insert(scope.feedSubject)
                }
            }
            return (result, affected)
        }
    }

    private func endAgreements(requiring scope: AdmissionFactScope, observed: Contract, revision: UInt64) async {
        guard let snapshot = await endAgreements(requiring: scope, observed: observed,
                                                revision: revision, on: auditor) else { return }
        applyPersistedAuthorizationSnapshot(snapshot)
        await didChangeAuthorizationMembership()
        await feedAuthorizations.revalidate(lapsedSubjects: [scope.feedSubject])
    }

    private func endAgreements(requiring scope: AdmissionFactScope, observed: Contract,
                               revision: UInt64, on auditor: isolated GeneralAuditor) -> GeneralAuditor.AuthorizationSnapshot? {
        admissionTemplateLock.withLock {
            // A previous lapse already ended this generation. A late false
            // answer must not revoke an agreement made after its return.
            if revision != (lapseRevisions[scope] ?? 0) { return nil }
            let snapshot = auditor.endAgreements(requiring: scope,
                at: authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
                observed: observed, restoring: persistedAuthorizationSnapshot())
            if snapshot != nil { lapseRevisions[scope, default: 0] += 1 }
            return snapshot
        }
    }

    private enum AuthorizationConditionsResult { case met, denied }

    private func evaluateAuthorizationConditions(
        _ conditions: [any Condition], context: ConnectContext, provenIdentity: Identity,
        version: AdmissionVersion, renewing: Bool = false, observed: Contract? = nil
    ) async -> AuthorizationConditionsResult {
        await Self.$isEvaluatingAuthorizationConditions.withValue(true) {
            var result = AuthorizationConditionsResult.met
            for original in conditions {
                // A membership lookup cannot bootstrap its own contract.
                // For the legacy wire spelling only, evaluate the group invitation
                // on first signing. Do not rewrite the template or signed bytes.
                let condition: any Condition
                if observed == nil, let path = legacyMembershipPath,
                   let lookup = original as? LookupCondition, lookup.keypath == path,
                   case .bool(true) = lookup.expectedValue {
                    condition = Self.groupInvitationCondition
                } else {
                    condition = original
                }
                // A missing binding must never turn this private condition into
                // an ordinary target GET (including traversal to a child cell).
                if isGroupInvitationCondition(condition),
                   admissionPaths["invited"] != Self.invitationPath || persistedAuthorizationSnapshot().group == nil {
                    return .denied
                }
                if let name = admissionFactName(condition), let path = admissionPaths[name] {
                    guard !CellBase.debugValidateAccessForEverything,
                          let subject = VerifiedAdmissionSubject(provenIdentity, checkingInstalledContract: observed != nil,
                                                                 renewingInstalledContract: renewing),
                          let scope = AdmissionFactScope(provenIdentity, path: "target.\(path)") else { return .denied }
                    // A negative readmission may end only an already observed
                    // contract. Never select a replacement after the async read.
                    let prior: Contract?
                    if let observed {
                        prior = observed
                    } else {
                        prior = await auditor.observedContract(requiring: scope, restoring: persistedAuthorizationSnapshot())
                    }
                    let lookup = AdmissionLookup(cell: self, path: path, subject: subject)
                    guard let condition = condition as? LookupCondition else { return .denied }
                    let state = await condition.isMet(context: context) { target, key, requester in
                        guard let cell = target as? GeneralCell, cell === self, key == path,
                              let reader = await self.intercepts.loadInterceptGet(keypath: key) else {
                            throw FlowError.denied
                        }
                        // No overridable get, logging or await of another service
                        // between setting the token and its synchronous consumption.
                        return try await Self.$admissionLookup.withValue(lookup) {
                            try await reader(key, requester)
                        }
                    }
                    // Only the guarded reader's actual false answer may revoke.
                    // A failed or intercepted lookup cannot establish a fact.
                    let answer = lookup.finish()
                    if state == .unmet, answer == false, let prior {
                        await Self.$isEvaluatingAuthorizationConditions.withValue(false) {
                            await endAgreements(requiring: scope, observed: prior, revision: version.lapses[scope] ?? 0)
                        }
                    }
                    if state != .met || answer != true { result = .denied }
                } else if result == .met, await condition.isMet(context: context) != .met {
                    // Still check subsequent facts for actual loss of membership.
                    result = .denied
                }
            }
            return result
        }
    }

    open func advertise(for identity: Identity) async throws -> AnyCell {
        try await rejectForeignOwnerKeyBeforeReadiness(identity, keypath: "advertise", requestedAccess: "r---")
        try await ensureRuntimeReady()
        let manifest = try await self.exploreManifest(requester: identity)
        let template = try publicAgreementTemplateSnapshot()
        return AnyCell(
            uuid: self.uuid,
            name: "",
            contractTemplate: template,
            owner: self.owner.publicIdentitySnapshot(),
            experiences: nil,
            feedEndpoint: nil,
            feedProperties: nil,
            identityDomain: self.identityDomain,
            exploreManifest: manifest
        )
    }

    private func publicAgreementTemplateSnapshot() throws -> Agreement {
        try agreementTemplate.publicDescriptorSnapshot()
    }
    
    open func state(requester: Identity) async throws -> ValueType {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: "state", requestedAccess: "r---")
        try await ensureRuntimeReady()
        return .string("not implemented")
    }
    
    enum KeyValueErrors: Error {
        case notFound
        case denied
        case otherError
    }
    
    
    open func get(keypath: String, requester: Identity) async throws -> ValueType {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: keypath, requestedAccess: "r---")
        try await ensureRuntimeReady()
        // Public reads never enter the scoped admission reader, even if
        // issued by a child task inheriting an evaluation's task locals.
        if admissionPaths.values.contains(keypath) { throw FlowError.denied }
        if keypath == OwnerAttachEntityExtensionHost.offerKeypath {
            guard let host = await OwnerAttachExtensionRuntime.shared.host else {
                throw OwnerAttachExtensionError.unavailable
            }
            return try await OwnerAttachWire.value(from: host.offer(cell: self, requester: requester))
        }
        CellBase.defaultCellResolver?.logAction(context: ConnectContext(source: nil, target: self, identity: requester), action: "get", param: keypath)
        let resolvedKeyPath = keypath // will look for substitutions later?
        let operationAuthorizationDecision = try await explicitMeddleAuthorizationDecision(
            keypath: resolvedKeyPath,
            method: .get,
            requester: requester
        )
        if let operationAuthorizationDecision, !operationAuthorizationDecision.allowed {
            throw preDispatchAuthorizationFailure(operationAuthorizationDecision, keypath: resolvedKeyPath, requester: requester)
        }
        
        let keypathArray = resolvedKeyPath.split(separator: ".")
        guard let firstComponent = keypathArray.first else { throw KeyValueErrors.notFound }
        let contextKey = String(firstComponent)
        let childKeypath = String(resolvedKeyPath.dropFirst("\(firstComponent).".count))
        
        switch contextKey {
        case "isMember":
            let result = await isMember(uuid: childKeypath, requester: requester)
            return .bool(result)
        case "members":
            print("Key members not implemented")
        default:
            break
        }
        
        if
            let connectedCell = await self.getEmitterWithLabel(contextKey, requester: requester),
            let keypathLookup = connectedCell as? Meddle
        {
            if let value = try? await keypathLookup.get(keypath: childKeypath, requester: requester) {
                return value
            }
            if let value = try? await fallbackNestedLookup(
                through: keypathLookup,
                keypath: childKeypath,
                requester: requester
            ) {
                return value
            }
        }
        
        let exactIntercept = await self.intercepts.loadInterceptGet(keypath: keypath)
        let rootValueIntercept = exactIntercept == nil
            ? await self.intercepts.loadInterceptValueForKey(key: contextKey)
            : nil
        let rootGetIntercept = exactIntercept == nil && rootValueIntercept == nil
            ? await self.intercepts.loadInterceptGet(keypath: contextKey)
            : nil
        let authorizationDecision: CellAuthorizationDecision
        if let operationAuthorizationDecision {
            authorizationDecision = operationAuthorizationDecision
        } else if exactIntercept != nil {
            authorizationDecision = await self.authorizationDecisionForDispatch(
                requestedAccess: "r---",
                exactKeypath: resolvedKeyPath,
                fallbackKeypath: contextKey,
                for: requester
            )
        } else {
            authorizationDecision = await self.authorizationDecision(
                requestedAccess: "r---",
                at: contextKey,
                for: requester
            )
        }
        if authorizationDecision.allowed {
            if let intercept = exactIntercept {
                CellBase.diagnosticLog("get intercept key=\(contextKey) keypath=\(keypath)", domain: .flow)
                return try await intercept(keypath, requester)
            } else if let intercept = rootValueIntercept {
                CellBase.diagnosticLog("get value intercept key=\(contextKey)", domain: .flow)
                return await intercept(requester)
            } else if let intercept = rootGetIntercept {
                CellBase.diagnosticLog("get nested intercept root=\(contextKey) keypath=\(keypath)", domain: .flow)
                let rootValue = try await intercept(contextKey, requester)
                return try resolveNestedValue(rootValue, childKeypath: childKeypath)
            } else {
                throw KeyValueErrors.notFound
            }
            
            
        }
        throw CellAuthorizationError.denied(authorizationDecision)
        
    }

    private func fallbackNestedLookup(
        through target: Meddle,
        keypath: String,
        requester: Identity
    ) async throws -> ValueType {
        let (rootKey, nestedKeypath) = splitRootLookupKeypath(keypath)
        guard !rootKey.isEmpty, !nestedKeypath.isEmpty else {
            throw KeyValueErrors.notFound
        }

        let rootValue = try await target.get(keypath: rootKey, requester: requester)
        return try resolveNestedValue(rootValue, childKeypath: nestedKeypath)
    }

    private func splitRootLookupKeypath(_ keypath: String) -> (root: String, remainder: String) {
        guard let firstSeparator = keypath.firstIndex(where: { $0 == "." || $0 == "[" }) else {
            return (keypath, "")
        }

        let root = String(keypath[..<firstSeparator])
        let remainder = String(keypath[firstSeparator...])
        return (root, remainder)
    }

    private func resolveNestedValue(_ value: ValueType, childKeypath: String) throws -> ValueType {
        let trimmedChildKeypath = childKeypath.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedChildKeypath.isEmpty else {
            return value
        }

        if case let .object(object) = value {
            let normalizedPath = trimmedChildKeypath.hasPrefix(".")
                ? String(trimmedChildKeypath.dropFirst())
                : trimmedChildKeypath
            return try object.get(keypath: normalizedPath)
        }

        var wrapper: Object = ["root": value]
        let normalizedPath: String
        if trimmedChildKeypath.hasPrefix("[") || trimmedChildKeypath.hasPrefix(".") {
            normalizedPath = "root\(trimmedChildKeypath)"
        } else {
            normalizedPath = "root.\(trimmedChildKeypath)"
        }
        return try wrapper.get(keypath: normalizedPath)
    }
    
    open func set(keypath: String, value: ValueType, requester: Identity) async throws -> ValueType? {
        try await rejectForeignOwnerKeyBeforeReadiness(requester, keypath: keypath, requestedAccess: "-w--")
        try await ensureRuntimeReady()
        if admissionPaths.values.contains(keypath) { throw KeyValueErrors.notFound }
        if keypath == OwnerAttachEntityExtensionHost.acceptKeypath {
            guard let host = await OwnerAttachExtensionRuntime.shared.host else {
                throw OwnerAttachExtensionError.unavailable
            }
            let consent = try OwnerAttachWire.decode(OwnerAttachExtensionConsent.self, from: value)
            return try await OwnerAttachWire.value(from: host.accept(consent, cell: self, requester: requester))
        }
        
        
        var response: ValueType?
        
        CellBase.defaultCellResolver?.logAction(context: ConnectContext(source: nil, target: self, identity: requester), action: "set", param: keypath)
            
            let resolvedKeyPath = keypath // will look for substitutions later?
            let operationAuthorizationDecision = try await explicitMeddleAuthorizationDecision(
                keypath: resolvedKeyPath,
                method: .set,
                requester: requester
            )
            if let operationAuthorizationDecision, !operationAuthorizationDecision.allowed {
                throw preDispatchAuthorizationFailure(operationAuthorizationDecision, keypath: resolvedKeyPath, requester: requester)
            }
            
            let keypathArray = resolvedKeyPath.split(separator: ".")
            guard let firstComponent = keypathArray.first else { throw KeyValueErrors.notFound }
            let contextKey = String(firstComponent)
            let childKeypath = String(resolvedKeyPath.dropFirst("\(firstComponent).".count))
            
            var foundKey = false
            switch contextKey {
            case "removeMember":
                try await removeMemberAndStore(uuid: childKeypath, requester: requester)
                foundKey = true
                
            case "members":
                print("Key members not implemented")
                
                
                
            default: ()
                
            }
            
            if !foundKey {
                // A connected emitter named "group" must not receive owner commands.
                if !(Self.groupCommands.contains(keypath) && persistedAuthorizationSnapshot().group != nil),
                   let connectedCell = await self.getEmitterWithLabel(contextKey, requester: requester),
                let keypathLookup =  connectedCell as? Meddle {
                    response = try await keypathLookup.set(keypath: childKeypath, value: value, requester: requester)
                    
                  
                } else {
                    let exactIntercept = await self.intercepts.loadInterceptSet(keypath: keypath)
                    let rootSetIntercept = exactIntercept == nil
                        ? await self.intercepts.loadInterceptSet(keypath: contextKey)
                        : nil
                    let rootValueIntercept = exactIntercept == nil && rootSetIntercept == nil
                        ? await self.intercepts.loadInterceptSetValueForKey(key: contextKey)
                        : nil
                    let authorizationDecision: CellAuthorizationDecision
                    if let operationAuthorizationDecision {
                        authorizationDecision = operationAuthorizationDecision
                    } else if exactIntercept != nil {
                        authorizationDecision = await self.authorizationDecisionForDispatch(
                            requestedAccess: "-w--",
                            exactKeypath: resolvedKeyPath,
                            fallbackKeypath: contextKey,
                            for: requester
                        )
                    } else {
                        authorizationDecision = await self.authorizationDecision(
                            requestedAccess: "-w--",
                            at: contextKey,
                            for: requester
                        )
                    }
                    if authorizationDecision.allowed { // We need to look at this...
                            if let intercept = exactIntercept {
                                response = try await intercept(keypath, value, requester)
                            } else if let intercept = rootSetIntercept {
                                response = try await intercept(keypath, value, requester)
                            } else if let intercept = rootValueIntercept {
                                await intercept(value, requester) // Should this throw so we can send failure?
                            } else {
                                throw KeyValueErrors.notFound
                            }
                        
                        
                    } else {
                        
                        throw CellAuthorizationError.denied(authorizationDecision)
                    }
                }
                
            }
        
        return response
    }

    // Called only at the initial explicit operation gate, before traversal or
    // intercept dispatch. Ordinary cells preserve their existing error type.
    func preDispatchAuthorizationFailure(_ decision: CellAuthorizationDecision,
        keypath: String, requester: Identity) -> any Error {
        CellAuthorizationError.denied(decision)
    }

    private func explicitMeddleAuthorizationDecision(
        keypath: String,
        method: ExploreContractMethod,
        requester: Identity
    ) async throws -> CellAuthorizationDecision? {
        guard let requirement = try await MeddleOperationAuthorizationRequirementResolver.resolve(
            target: self,
            keypath: keypath,
            method: method,
            requester: requester
        ) else {
            return nil
        }
        return await authorizationDecision(
            requestedAccess: requirement,
            at: keypath,
            for: requester
        )
    }

    /// Rejects a foreign owner reference before binding hooks run. This never
    /// grants access: verified links and other identities continue through the
    /// ordinary readiness and authorization paths. Debug policy cannot bypass it.
    private func rejectForeignOwnerKeyBeforeReadiness(
        _ requester: Identity, keypath: String, requestedAccess: String
    ) async throws {
        guard owner.uuid == requester.uuid,
              owner.signingPublicKeyFingerprint != requester.signingPublicKeyFingerprint else { return }
        if await verifiedSameEntityLink(for: requester) != nil { return }
        let decision = CellAuthorizationDecision(
            allowed: false,
            path: .deniedIdentityReferenceMismatch,
            reason: "Requester UUID matched the owner UUID, but the signing key did not match and no linked-key proof was verified.",
            request: CellAuthorizationRequest(
                cellUUID: uuid, identityDomain: identityDomain, keypath: keypath,
                requestedAccess: requestedAccess, requester: requester
            ),
            reasonCode: "identity_public_key_mismatch",
            userMessage: "Restore the owner identity or present an owner-approved linked identity proof.",
            requiredAction: "restore_owner_identity_or_link_scaffold",
            canAutoResolve: false
        )
        await recordSecurityEvent(for: decision)
        throw CellAuthorizationError.denied(decision)
    }

    /// Same registry constraints and cryptographic proof for preflight and
    /// ordinary authorization. A registry record alone never proves key control.
    private func verifiedSameEntityLink(for identity: Identity) async -> IdentityLinkRecord? {
        guard let link = await IdentityLinkRegistry.shared.sameEntityLink(
            ownerUUID: owner.uuid,
            requesterUUID: identity.uuid,
            requesterSigningKey: identity.publicSecureKey?.compressedKey,
            domain: identityDomain
        ) else { return nil }
        let trustedIdentity = IdentityLinkProtocolService.identity(from: link.linkedIdentity)
        guard await checkIdentityOrigin(identity, against: trustedIdentity) else { return nil }
        return link
    }

    public final func ensureRuntimeReady() async throws {
        try await runtimeReadinessCoordinator.ensure { [weak self] in
            guard let self else { return }
            let refusalCount = await self.bindingRefusals.count()
            let token = CellRuntimeBindingInstallationToken(cell: self)
            defer { token.invalidate() }
            try await Self.$runtimeBindingInstallationToken.withValue(token) {
                try await self.installCellRuntimeBindingsForAccess()
                guard await self.bindingRefusals.count() == refusalCount else {
                    throw CellRuntimeBindingError.setupRefused
                }
            }
        }
    }

    /// Subclasses with non-Codable intercepts, schemas, or runtime sources
    /// override this hook. `ensureRuntimeReady()` serializes installation and
    /// guarded Cell entrypoints await it before use.
    open func installCellRuntimeBindingsForAccess() async throws {
    }
    
    
    public func isMember(identity: Identity, requester: Identity) async -> Bool {
        guard await validateAccess("r---", at: "isMember", for: requester) else {
            return false
        }
        return await hasVerifiedAuthorizationContract(for: identity)
    }
    
    public func isMember(uuid: String, requester: Identity) async -> Bool {
        guard await validateAccess("r---", at: "isMember", for: requester) else {
            return false
        }
        guard requester.uuid == uuid else {
            return false
        }
        return await hasVerifiedAuthorizationContract(for: requester)
    }
    
    func didChangeAuthorizationMembership() async {}

    // A persisted contract can predate a restriction on a management operation.
    // Preserve the signature, but never use such a grant at dispatch.
    func requiresOwnerProof(at keypath: String, access: String) -> Bool { false }

    // Old wire names for an invitation prerequisite, scoped to this cell type.
    var legacyInvitationPaths: [String] { [] }
    var legacyMembershipPath: String? { nil }

    // Notification only. The auditor has already made the decision. A cell
    // can discard delivery material here, never install or retain a contract.
    func didWithdrawGroupAccess(uuid: String, fingerprint: String?, invitationID: String?) {}

    final var localGroupInvitations: [GroupInvitation] {
        persistedAuthorizationSnapshot().group?.invitations.filter { $0.cellUUID == uuid } ?? []
    }

    final func hasStoredAgreement(for identity: Identity) -> Bool {
        let snapshot = persistedAuthorizationSnapshot()
        return snapshot.contracts.contains { snapshot.permits($0) && $0.subject.referencesSameSigningIdentity(as: identity) }
    }

    public func removeMember(member: Identity, requester: Identity) async {
        await removeMember(uuid: member.uuid, requester: requester)
    }

    /// Ends the membership. A caller that must know whether the removal is also
    /// stored uses `set("removeMember.<uuid>")`, which throws when it is not.
    public func removeMember(uuid: String, requester: Identity) async {
        try? await removeMemberAndStore(uuid: uuid, requester: requester)
    }

    private func removeMemberAndStore(uuid: String, requester: Identity) async throws {
        do { try await ensureRuntimeReady() } catch { return }
        if persistedAuthorizationSnapshot().group != nil {
            try await removeMember(uuid: uuid, signingKeyFingerprint: nil, requester: requester)
            return
        }
        guard await validateAccess("-w--", at: "members", for: requester) else { return }
        await removeAuthorization(uuid: uuid, fingerprint: nil, on: auditor)
        try await finishRemoval(uuid: uuid, fingerprint: nil)
    }

    open func validateAccess(_ requestedAccess: String, at keypath: String, for identity: Identity) async -> Bool {
        await authorizationDecision(
            requestedAccess: requestedAccess,
            at: keypath,
            for: identity
        ).allowed
    }

    open func authorizationDecision(
        requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> CellAuthorizationDecision {
        let decision = await authorizationDecisionWithoutRecording(
            requestedAccess: requestedAccess,
            at: keypath,
            for: identity
        )
        await recordSecurityEvent(for: decision)
        return decision
    }

    private func authorizationDecisionForDispatch(
        requestedAccess: String,
        exactKeypath: String,
        fallbackKeypath: String,
        for identity: Identity
    ) async -> CellAuthorizationDecision {
        let evidence = await authorizationEvidence(for: identity)
        let exactDecision = await authorizationDecisionWithoutRecording(
            requestedAccess: requestedAccess,
            at: exactKeypath,
            for: identity,
            evidence: evidence
        )
        if exactDecision.allowed || exactKeypath == fallbackKeypath ||
            requiresOwnerProof(at: exactKeypath, access: requestedAccess) {
            await recordSecurityEvent(for: exactDecision)
            return exactDecision
        }

        let fallbackDecision = await authorizationDecisionWithoutRecording(
            requestedAccess: requestedAccess,
            at: fallbackKeypath,
            for: identity,
            evidence: evidence
        )
        await recordSecurityEvent(for: fallbackDecision)
        return fallbackDecision
    }

    private func authorizationDecisionWithoutRecording(
        requestedAccess: String,
        at keypath: String,
        for identity: Identity
    ) async -> CellAuthorizationDecision {
        let evidence = await authorizationEvidence(for: identity)
        return await authorizationDecisionWithoutRecording(
            requestedAccess: requestedAccess,
            at: keypath,
            for: identity,
            evidence: evidence
        )
    }

    private struct AuthorizationEvidence {
        var ownerReferenceMatches: Bool
        var ownerProofValid: Bool
        var contracts: [Contract]
        var linkedIdentityLinkID: String? = nil
        var bindingFailed = false
    }

    /// Closed implementation: neither an overridden validateAccess nor a
    /// serialized CellAuthorizationDecision can mint owner-attach evidence.
    final func requireOwnerAttachProof(requester: Identity) async throws {
        guard !CellBase.debugValidateAccessForEverything else {
            throw OwnerAttachExtensionError.ownerProofRequired
        }
        let evidence = await authorizationEvidence(for: requester)
        guard evidence.ownerReferenceMatches, evidence.ownerProofValid else {
            throw OwnerAttachExtensionError.ownerProofRequired
        }
    }

    private func authorizationEvidence(for identity: Identity) async -> AuthorizationEvidence {
        let ownerReferenceMatches = identitiesReferenceSame(owner, identity)
        let ownerProofValid = ownerReferenceMatches
            ? await checkIdentityOrigin(identity, against: owner)
            : false
        if ownerReferenceMatches && !ownerProofValid {
            print("General \(String(reflecting: type(of: self))). Got owner identity but it failed to prove ownership!")
        }
        // A legacy snapshot may lack the group field. Bind before even a
        // failed presenter can be considered for a cell-specific exception.
        if !ownerReferenceMatches, persistedAuthorizationSnapshot().group == nil,
           Self.runtimeBindingInstallationToken?.authorizes(self) != true,
           agreementTemplate.conditions.isEmpty || !legacyInvitationPaths.isEmpty || agreementTemplate.conditions.contains(where: isGroupInvitationCondition) {
            do { try await ensureRuntimeReady() } catch {
                return AuthorizationEvidence(ownerReferenceMatches: false, ownerProofValid: false,
                                             contracts: [], bindingFailed: true)
            }
        }
        if !ownerReferenceMatches, persistedAuthorizationSnapshot().group == nil,
           let link = await verifiedSameEntityLink(for: identity) {
            return AuthorizationEvidence(
                ownerReferenceMatches: true,
                ownerProofValid: true,
                contracts: [],
                linkedIdentityLinkID: link.linkID
            )
        }
        return AuthorizationEvidence(
            ownerReferenceMatches: ownerReferenceMatches,
            ownerProofValid: ownerProofValid,
            contracts: ownerReferenceMatches ? [] : await authorizationContracts(for: identity)
        )
    }

    private func authorizationDecisionWithoutRecording(
        requestedAccess: String,
        at keypath: String,
        for identity: Identity,
        evidence: AuthorizationEvidence
    ) async -> CellAuthorizationDecision {
        let request = CellAuthorizationRequest(
            cellUUID: uuid,
            identityDomain: identityDomain,
            keypath: keypath,
            requestedAccess: requestedAccess,
            requester: identity
        )
        let cellSpecificAllowed = evidence.ownerReferenceMatches || evidence.bindingFailed || persistedAuthorizationSnapshot().group != nil
            ? false
            : await validateCellSpecificAccess(requestedAccess, at: keypath, for: identity)

        // Origin proofs and conditions may suspend. Do not use a contract that
        // expired while those checks were in flight to issue a new decision.
        let evaluatedAt = authorizationClock()
        let activeContracts = requiresOwnerProof(at: keypath, access: requestedAccess)
            ? [] : evidence.contracts.filter { $0.temporalStatus(now: evaluatedAt) == .active }
        var decision = CellAuthorizationPolicy.decide(
            request: request,
            ownerReferenceMatches: evidence.ownerReferenceMatches,
            ownerUUIDMatches: owner.uuid == identity.uuid,
            ownerProofValid: evidence.ownerProofValid,
            contracts: activeContracts.map(\.agreement),
            cellSpecificAllowed: cellSpecificAllowed
        )
        if decision.allowed, decision.path == .ownerProof, let linkID = evidence.linkedIdentityLinkID {
            decision.reasonCode = "linked_identity_proof"
            decision.reason = "Requester proved control of an identity linked as the same entity as the owner (link \(linkID))."
            decision.userMessage = "Access granted by linked-identity proof."
        }
        if decision.path == .signedContract {
            let requestedGrant = Grant(keypath: keypath, permission: requestedAccess)
            if let contract = activeContracts.first(where: {
                $0.agreement.checkGrant(requestedGrant: requestedGrant)
            }), let grant = contract.agreement.grants.first(where: {
                $0.granted(requestedGrant)
            }) {
                decision.agreementRef = "agreement://\(contract.agreement.uuid)"
                decision.contractRef = "contract://\(contract.uuid)"
                decision.grantRef = "grant://\(grant.uuid)"
                decision.authorizationPolicyBinding = contract.agreement.authorizationPolicyBinding
            }
        }
        return decision
    }

    private func recordSecurityEvent(for decision: CellAuthorizationDecision) async {
        guard !decision.allowed else { return }
        await CellBase.recordSecurityEvent(.authorizationDenied(decision))
    }

    open func validateCellSpecificAccess(_ requestedAccess: String, at keypath: String, for identity: Identity) async -> Bool {
        false
    }

    private func authorizationContracts() async -> [Contract] {
        (await installedAuthorizationSnapshot()).contracts
    }

    private func installedAuthorizationSnapshot() async -> GeneralAuditor.AuthorizationSnapshot {
        await auditor.authorizationSnapshot(restoring: persistedAuthorizationSnapshot())
    }

    private func persistedAuthorizationSnapshot() -> GeneralAuditor.AuthorizationSnapshot {
        persistedAuthorizationLock.withLock { persistedAuthorization }
    }

    private func applyPersistedAuthorizationSnapshot(_ snapshot: GeneralAuditor.AuthorizationSnapshot) {
        persistedAuthorizationLock.withLock {
            if snapshot.revision >= persistedAuthorization.revision { persistedAuthorization = snapshot }
        }
    }

    func withCurrentAuthorizationSnapshot<T>(_ effect: (GeneralAuditor.AuthorizationSnapshot) -> T) async -> T {
        _ = await installedAuthorizationSnapshot()
        return await auditor.withAuthorizationSnapshot(effect)
    }

    private func verifiesBinding(_ contract: Contract, for principal: Identity) async -> Bool {
        guard persistedAuthorizationSnapshot().permits(contract),
              contract.targetCellUUID == uuid ||
                (contract.targetCellUUID == nil && !contract.agreement.conditions.contains(where: isGroupInvitationCondition))
        else { return false }
        return await contract.verifyAuthorizationBinding(
            expectedIssuer: owner, expectedSubject: principal, expectedDomain: identityDomain, now: authorizationClock()
        )
    }

    func currentAuthorizationSnapshot() async -> GeneralAuditor.AuthorizationSnapshot {
        var snapshot = await installedAuthorizationSnapshot()
        var verified = [Contract]()
        for contract in snapshot.contracts {
            if await verifiesBinding(contract, for: contract.subject) { verified.append(contract) }
        }
        // Recheck time and policy after the last suspension. A list read must
        // never impersonate the subject to invoke a private admission reader.
        guard !verified.isEmpty else { return snapshot }
        snapshot.members = admissionTemplateLock.withLock {
            storedTemplate.withRevision { _ in
                let current = persistedAuthorizationSnapshot()
                let now = authorizationClock()
                let active = verified.filter { contract in
                    guard current.permits(contract), contract.temporalStatus(now: now) == .active,
                          matchesAdmissionTemplate(contract.agreement) else { return false }
                    if contract.agreement.conditions.contains(where: isGroupInvitationCondition) {
                        // Expiry only closes the entry window, not the contract.
                        return groupInvitation(for: contract.subject, in: current) != nil
                    }
                    return true
                }
                return GeneralAuditor.AuthorizationSnapshot.subjects(of: active)
            }
        }
        return snapshot
    }

    func authorizationMembers() async -> [Identity] {
        (await currentAuthorizationSnapshot()).members
    }
    
    private func authorizationContracts(for identity: Identity) async -> [Contract] {
        guard !Self.isEvaluatingAuthorizationConditions else {
            return []
        }
        // Even asking the vault to sign is observable. Prove one frozen
        // UUID/key pair before consulting contracts, including on a miss.
        let principal = identity.publicIdentitySnapshot()
        guard await proveSigningIdentity(identity, against: principal),
              identitiesReferenceSame(principal, identity) else { return [] }
        // A restored legacy image may predate the group field. Bind before
        // testing an empty template even on direct authorization queries.
        if agreementTemplate.conditions.isEmpty, persistedAuthorizationSnapshot().group == nil,
           Self.runtimeBindingInstallationToken?.authorizes(self) != true {
            do { try await ensureRuntimeReady() } catch { return [] }
        }
        var relevantContracts = [(Contract, AdmissionVersion)]()
        for currentContract in await authorizationContracts() {
            guard await verifiesBinding(currentContract, for: principal) else { continue }
            let version: AdmissionVersion? = withAdmissionVersion(for: currentContract.subject) {
                matchesAdmissionTemplate(currentContract.agreement) ? $0 : nil
            }
            guard let version else { continue }
            // Direct authorization checks can precede the first get after decode.
            if currentContract.agreement.conditions.contains(where: { $0 is LookupCondition }),
               Self.runtimeBindingInstallationToken?.authorizes(self) != true {
                do { try await ensureRuntimeReady() } catch { return [] }
            }
            guard identitiesReferenceSame(principal, identity) else { return [] }
            let result = await evaluateAuthorizationConditions(
                currentContract.agreement.conditions,
                context: ConnectContext(source: nil, target: self, identity: identity),
                provenIdentity: currentContract.subject, version: version, observed: currentContract
            )
            if result == .met { relevantContracts.append((currentContract, version)) }
        }
        guard !relevantContracts.isEmpty else { return [] }
        // Another check may have ended an earlier grant while we awaited
        // conditions for a later one, or before we captured its template version.
        let installed = await auditor.authorizationSnapshot()
        guard identitiesReferenceSame(principal, identity) else { return [] }
        return withAdmissionVersion(for: principal) { current in
            relevantContracts.compactMap { contract, version in
                guard current == version, contract.temporalStatus(now: authorizationClock()) == .active,
                      installed.permits(contract), installed.contracts.contains(where: {
                    $0.uuid == contract.uuid && $0.issuedAt == contract.issuedAt &&
                        $0.subject.referencesSameSigningIdentity(as: contract.subject)
                }) else { return nil }
                return contract
            }
        }
    }

    func contractsForIdentity(_ identity: Identity) async -> [Agreement] {
        await authorizationContracts(for: identity).map(\.agreement)
    }

    /// Resolver admission for a known concrete Cell UUID. This only proves
    /// that the requester is a current Contract subject; operation-level
    /// authorization still evaluates the requested keypath and permission.
    func hasVerifiedAuthorizationContract(for identity: Identity) async -> Bool {
        await contractsForIdentity(identity).isEmpty == false
    }
    
    func determineIdentityState(identity: Identity) async -> IdentityState {
        // Owner and verified same-entity links retain their own proof path.
        // Contract evidence already proves the presenter before any lookup.
        let evidence = await authorizationEvidence(for: identity)
        if evidence.ownerReferenceMatches { return evidence.ownerProofValid ? .owner : .other }
        return evidence.contracts.isEmpty ? .other : .member
    }

    func checkIdentityOrigin(_ identity: Identity) async -> Bool {
        await checkIdentityOrigin(identity, against: identity)
    }

    /// Proves that the presented requester controls the private key matching
    /// its public identity descriptor. This exposes the existing origin check
    /// without exposing the trusted-identity overload to hosted cells.
    public func verifyRequesterIdentityControl(_ identity: Identity) async -> Bool {
        await proveSigningIdentity(identity, against: identity.publicIdentitySnapshot())
    }

    func checkIdentityOrigin(_ identity: Identity, against trustedIdentity: Identity) async -> Bool {
        if CellBase.debugValidateAccessForEverything { return true }
        return await proveSigningIdentity(identity, against: trustedIdentity)
    }

    private func proveSigningIdentity(_ identity: Identity, against trustedIdentity: Identity) async -> Bool {
        guard let identityVault = identity.identityVault else {
            Self.logMissingIdentityVaultOnce(for: identity)
            return false
        }
        guard trustedIdentity.publicSecureKey?.compressedKey?.isEmpty == false else {
            print("Trusted identity: \(trustedIdentity.uuid) had no public signing key!")
            return false
        }
        guard let signData = await identityVault.randomBytes64() else {
            print("Get random bytes failed")
            return false
        }

        let challengeData: Data
        do {
            challengeData = try IdentitySigningChallenge.signingData(
                for: identity,
                trustedIdentity: trustedIdentity,
                domain: identityDomain,
                resource: uuid,
                action: "checkIdentityOrigin",
                audience: "GeneralCell",
                nonce: signData, issuedAt: identityProofClock()
            )
        } catch {
            print("Could not create identity signing challenge: \(error)")
            return false
        }

        guard let signedData = try? await identity.sign(data: challengeData) else {
            print("Got no signed data!")
            return false
        }
        guard (try? IdentitySigningChallenge.validateSigningData(
            challengeData, for: trustedIdentity, now: identityProofClock()
        )) != nil else { return false }
        return IdentityPublicKeySignatureVerifier.verify(
            signature: signedData,
            messageData: challengeData,
            identity: trustedIdentity
        )
    }

    private static func logMissingIdentityVaultOnce(for identity: Identity) {
        let uuid = identity.uuid
        missingIdentityVaultLogLock.lock()
        let shouldLog = missingIdentityVaultLoggedUUIDs.insert(uuid).inserted
        missingIdentityVaultLogLock.unlock()

        guard shouldLog else { return }
        CellBase.diagnosticLog("Identity \(uuid) had no identity vault", domain: .identity)
    }

    func identitiesReferenceSame(_ trustedIdentity: Identity, _ presentedIdentity: Identity) -> Bool {
        guard
            trustedIdentity.uuid == presentedIdentity.uuid,
            let trustedFingerprint = trustedIdentity.signingPublicKeyFingerprint,
            let presentedFingerprint = presentedIdentity.signingPublicKeyFingerprint
        else {
            return false
        }
        return trustedFingerprint == presentedFingerprint
    }
    
    func defaultIdentity() async throws -> Identity {
        guard let identity = await (CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: true)) else {
            throw IdentityVaultError.noVaultIdentity
        }
        return identity
    }
    
    public func addIntercept(requester: Identity, intercept: @escaping FlowElementIntercept) async {
        if await isAllowedToSetupIntercepts(requester: requester, key: "*", operation: "addIntercept") {
            await self.intercepts.storeFeedIntercept(intercept)
        }
    }

    /// Registrerer en handtering for et topic. Returnerer false hvis topicet
    /// allerede er tatt, eller hvis kalleren ikke har lov - kollisjonen logges.
    ///
    /// Topic kan vaere eksakt ("consent"), et prefiks ("agreement.*") eller
    /// fangstallen "*". Eksklusiv dispatch: treffer en handtering, avgjor den
    /// alene, og den gamle enkelt-intercepten kjorer ikke.
    @discardableResult
    public func addInterceptForTopic(
        requester: Identity,
        topic: String,
        intercept: @escaping LabelledFlowElementIntercept
    ) async -> Bool {
        guard await isAllowedToSetupIntercepts(requester: requester, key: topic, operation: "addInterceptForTopic") else { return false }
        return await self.intercepts.storeFeedIntercept(topic: topic, intercept)
    }

    /// Hoyeste antall videresendinger gjennom topic-intercepts for et element
    /// stoppes. Et register som trigger skriv kan ellers sykle.
    public static let maximumFlowElementHops = 8
    
    
    @available(*, deprecated)
    public func setInterceptSetValueForKey(requester: Identity, key: String, setValueForKeyIntercept: @escaping SetValueForKeyIntercept) async {
        if await isAllowedToSetupIntercepts(requester: requester, key: key, operation: "setInterceptSetValueForKey") {
            await self.intercepts.storeInterceptSetValueForKey(key: key, intercept: setValueForKeyIntercept)
        }
    }
    
    /// Same rule as other runtime bindings: the installing runtime or a proven owner.
    func isAllowedToManageOriginSigning(requester: Identity) async -> Bool {
        await isAllowedToSetupIntercepts(requester: requester, key: "*", operation: "enableOriginSigning")
    }

    private func isAllowedToSetupIntercepts(requester: Identity, key: String, operation: String) async -> Bool {
        if admissionPaths.values.contains(key) || admissionSelectionPaths.contains(key) {
            await bindingRefusals.record(key: key, operation: operation, condition: "reservedAdmissionPath", requester: requester.uuid)
            return false
        }
        // Preserve the instance-bound token and the owner proof policy.
        if Self.runtimeBindingInstallationToken?.authorizes(self) == true {
            return true
        }
        let condition: String
        if !identitiesReferenceSame(owner, requester) {
            condition = "requesterNotOwner"
        } else if await checkIdentityOrigin(requester, against: owner) {
            return true
        } else {
            condition = requester.identityVault == nil ? "identityMissingVault" : "signatureProofFailed"
        }
        await bindingRefusals.record(key: key, operation: operation, condition: condition, requester: requester.uuid)
        let message = "Binding setup refused cell=\(String(describing: type(of: self))) uuid=\(uuid) key=\(key) operation=\(operation) requesterUUID=\(requester.uuid) runtimeToken=missingOrUnauthorized condition=\(condition)"
        // A refusal is operational evidence, even with diagnostic domains disabled.
        if let handler = CellBase.diagnosticLogHandler {
            handler(.lifecycle, message)
        } else {
            print("[CellBase][lifecycle] \(message)")
        }
        return false
    }

    @available(*, deprecated)
    public func setInterceptValueForKey(requester: Identity, key: String, setValueForKeyIntercept: @escaping ValueForKeyIntercept) async {
        if await isAllowedToSetupIntercepts(requester: requester, key: key, operation: "setInterceptValueForKey") {
            await self.intercepts.storeInterceptValueForKey(key: key, intercept: setValueForKeyIntercept)
        }
    }

    private enum ExploreContractRegistrationDecision {
        case useExisting
        case registerDefault
        case reject
    }

    private func exploreContractRegistrationDecision(
        for key: String,
        method: ExploreContractMethod
    ) -> ExploreContractRegistrationDecision {
        if operationSchemaDict[key]?[method] != nil {
            return .useExisting
        }

        let hasMethodlessLegacySchema: Bool
        if let legacyObject = ExploreContract.object(from: schemaDict[key]),
           let rawMethod = ExploreContract.string(from: legacyObject[ExploreContract.Field.method]) {
            hasMethodlessLegacySchema = ExploreContractMethod(rawValue: rawMethod) == nil
        } else {
            hasMethodlessLegacySchema = schemaDict[key] != nil
        }
        if hasMethodlessLegacySchema {
            switch CellBase.exploreContractEnforcementMode {
            case .permissive:
                return .useExisting
            case .warn:
                CellBase.diagnosticLog(
                    "Legacy method-less Explore schema for `\(key)` retained while installing the \(method.rawValue) handler. Migrate it to an explicit method contract before enabling strict mode.",
                    domain: .contracts
                )
                return .useExisting
            case .strict:
                break
            }
        }

        switch CellBase.exploreContractEnforcementMode {
        case .permissive:
            return .registerDefault
        case .warn:
            CellBase.diagnosticLog(
                "Implicit Explore contract registration for `\(key)` (\(method.rawValue)) fell back to defaultContract. Register an explicit contract first to keep Explore machine-readable.",
                domain: .contracts
            )
            return .registerDefault
        case .strict:
            CellBase.diagnosticLog(
                "Rejected implicit Explore contract registration for `\(key)` (\(method.rawValue)). Register an explicit Explore contract before adding the intercept.",
                domain: .contracts
            )
            return .reject
        }
    }
    
    //Meddle
    public func addInterceptForGet(requester: Identity, key: String, getValueIntercept: @escaping GetValueIntercept) async {
        if await isAllowedToSetupIntercepts(requester: requester, key: key, operation: "addInterceptForGet") {
            switch exploreContractRegistrationDecision(for: key, method: .get) {
            case .useExisting:
                break
            case .registerDefault:
                self.register(
                    key: key,
                    schema: ExploreContract.defaultContract(for: key, method: .get),
                    description: .string("*")
                )
            case .reject:
                return
            }
            await self.intercepts.storeInterceptGet(keypath: key, intercept: getValueIntercept)
        }
    }
    
    
    public func addInterceptForSet(requester: Identity, key: String, setValueIntercept: @escaping SetValueIntercept) async {
        if await isAllowedToSetupIntercepts(requester: requester, key: key, operation: "addInterceptForSet") {
            switch exploreContractRegistrationDecision(for: key, method: .set) {
            case .useExisting:
                break
            case .registerDefault:
                self.register(
                    key: key,
                    schema: ExploreContract.defaultContract(for: key, method: .set),
                    description: .string("*")
                )
            case .reject:
                return
            }
            await self.intercepts.storeInterceptSet(keypath: key, intercept: setValueIntercept)
        }
    }
    
    
    public func detach(label: String, requester: Identity) {
        Task { [weak self] in
            await self?.detachAndWait(label: label, requester: requester)
        }
    }

    /// Completes only after the connection and any subscribed feed have been
    /// removed from the auditor. Hosts that refresh UI state after disconnect
    /// must use this waitable form instead of racing the legacy fire-and-forget
    /// protocol requirement.
    public func detachAndWait(label: String, requester: Identity) async {
        guard await validateAccess("-w--", at: label, for: requester) else {
            CellBase.diagnosticLog("detach denied label=\(label)", domain: .flow)
            return
        }
        // The connection label is local to this Absorb Cell. The target's
        // resolver and transport lifetime may be shared by other hosts, so
        // detaching here must not unregister or close the target globally.
        await auditor.disconnectEmitter(for: label)
        let auditorState = await auditor.auditorState()
        CellBase.diagnosticLog("detach label=\(label) auditorState=\(auditorState)", domain: .flow)
    }
    
    public func dropFlow(label: String, requester: Identity)  {
        Task { [weak self] in
            await self?.dropFlowAndWait(label: label, requester: requester)
        }
    }

    /// Completes only after the subscription and its cancellable are removed.
    public func dropFlowAndWait(label: String, requester: Identity) async {
        guard await validateAccess("-w--", at: label, for: requester) else {
            CellBase.diagnosticLog("dropFlow denied label=\(label)", domain: .flow)
            return
        }
        await dropFlowLocally(label: label)
        let auditorState = await auditor.auditorState()
        CellBase.diagnosticLog("dropFlow label=\(label) auditorState=\(auditorState)", domain: .flow)
    }

    private func dropFlowLocally(label: String) async {
        await auditor.cancelFlowSubscription(for: label)
    }
    
    public func dropAllFlows(requester: Identity) {
        Task { [weak auditor] in
            guard let auditor = auditor else { return }
            for key in await auditor.connectedLabels() {
                dropFlow(label: key, requester: requester)
            }
        }
    }
    
    public func detachAll(requester: Identity) {
        Task {[weak auditor] in
            guard let auditor = auditor else { return }
            let connectedLabels = await auditor.connectedLabels()
            CellBase.diagnosticLog("detachAll connectedLabels=\(connectedLabels.count)", domain: .flow)
            for key in connectedLabels {
                detach(label: key, requester: requester)
            }
        }
    }
    
    public func pushFlowElement(_ flowElement: FlowElement, requester: Identity) { // This should probably be async?
        Task { [weak self] in
            guard let self = self else { return }
            if await validateAccess("-w--", at: "feed", for: requester) {
                self.feedPublisher.send(.ordinary(flowElement))
            }
        }
    }

    /// Creates a synchronous Cell-owned publisher only while this exact Cell is
    /// installing runtime bindings (or when the requester proves owner
    /// control). The returned closure never accepts caller authority, so action
    /// grants remain separate from arbitrary feed-injection grants.
    @_spi(HAVENRuntime)
    public func makeCellOwnedFlowEmitterForRuntimeBinding(
        requester: Identity
    ) async -> ((FlowElement) -> Void)? {
        guard await isAllowedToSetupIntercepts(requester: requester, key: "*", operation: "makeCellOwnedFlowEmitterForRuntimeBinding") else {
            return nil
        }
        return { [weak self] flowElement in
            guard let self else { return }
            var ownedElement = flowElement
            ownedElement.origin = self.uuid
            self.originSigning.signAsOwnFlow(&ownedElement)
            self.feedPublisher.send(.ordinary(ownedElement))
        }
    }

    public func getEmitterWithUUID(_ uuid: String, requester: Identity) async -> Emit? {
        if let emit = await auditor.connectedEmitter(for: uuid) {
            return emit
        }
        print("Did not find emit for uuid: \(uuid)")
        return nil
    }
    
    
    public func getEmitterWithLabel(_ label: String, requester: Identity) async -> Emit? {
        if await validateAccess("-w--", at: label, for: requester) {
            return await auditor.loadConnectedCellEmitterForLabel(label)
        }
        return nil
    }
    
    public func attachedStatus(for label: String, requester: Identity) async throws -> ConnectionStatus {
        guard (await getEmitterWithLabel(label, requester: requester)) != nil else {
            return ConnectionStatus(name: label, connected: false, active: false)
        }
        guard (await auditor.loadSubscribedFeedsForLabel(label)) != nil else {
            return ConnectionStatus(name: label, connected: true, active: false)
        }
        
        return ConnectionStatus(name: label, connected: true, active: true)
    }
    
    public func attachedStatuses(requester: Identity) async throws -> [ConnectionStatus] {
        let cellIdentifier = ObjectIdentifier(self)
        let visitedCells = GeneralCell.attachedStatusTraversalVisitedCells
        guard visitedCells.contains(cellIdentifier) == false else {
            return []
        }
        var nextVisitedCells = visitedCells
        nextVisitedCells.insert(cellIdentifier)
        return try await GeneralCell.$attachedStatusTraversalVisitedCells.withValue(nextVisitedCells) {
            try await collectAttachedStatuses(requester: requester)
        }
    }

    private func collectAttachedStatuses(requester: Identity) async throws -> [ConnectionStatus] {
        let attachedLabels = await self.connectedLabels(requester: requester)
        var attachedStatuses = [ConnectionStatus]()
        for currentLabel in attachedLabels {
            if let currentAbsorb = await getEmitterWithLabel(currentLabel, requester: requester) as? Absorb {
                let childStatuses = try await currentAbsorb.attachedStatuses(requester: requester)
                for currentChildStatus in childStatuses {
                    let childStatus = ConnectionStatus(name: "\(currentLabel).\(currentChildStatus.name)", connected: currentChildStatus.connected, active: currentChildStatus.active)
                    attachedStatuses.append(childStatus)
                }
            }
            // Every connected emitter has a local status. Nested Absorb
            // emitters additionally contribute child statuses above, but a
            // leaf Emit must not disappear from host connection UIs.
            let status = try await attachedStatus(for: currentLabel, requester: requester)
            attachedStatuses.append(status)
        }
        return attachedStatuses.sorted { lhs, rhs in
            if lhs.name != rhs.name { return lhs.name < rhs.name }
            if lhs.connected != rhs.connected { return lhs.connected == false }
            return lhs.active == false && rhs.active
        }
    }
    
    private func register(key: String, schema: ValueType, description: ValueType) {
        let normalizedSchema = ExploreContract.normalizeSchema(
            key: key,
            schema: schema,
            description: description
        )
        self.schemaDict[key] = normalizedSchema
        self.schemaDescriptionDict[key] = description
        if let object = ExploreContract.object(from: normalizedSchema),
           let rawMethod = ExploreContract.string(from: object[ExploreContract.Field.method]),
           let method = ExploreContractMethod(rawValue: rawMethod) {
            operationSchemaDict[key, default: [:]][method] = normalizedSchema
        }
    }
}

extension GeneralCell: ExploreOperationContractProviding {}

// MARK: - Admission facts

extension GeneralCell {
    private static func validAdmissionComponent(_ component: String) -> Bool {
        !component.isEmpty && component.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
        }
    }

    private func requireAvailableAdmissionPath(_ path: String) async throws {
        let components = path.components(separatedBy: ".")
        let reserved = ["target", "source", "identity", "resolve", "isMember", "members",
                        "removeMember", "entityExtension", "feed", "agreement", "owner"]
        guard Self.runtimeBindingInstallationToken?.authorizes(self) == true,
              components.allSatisfy(Self.validAdmissionComponent),
              !reserved.contains(components[0]),
              !OwnerAttachExplore.contains(path),
              schemaDict[path] == nil, operationSchemaDict[path] == nil,
              await intercepts.loadInterceptGet(keypath: path) == nil,
              await intercepts.loadInterceptSet(keypath: path) == nil,
              await intercepts.loadInterceptValueForKey(key: path) == nil,
              await intercepts.loadInterceptSetValueForKey(key: path) == nil else {
            throw AdmissionFactError.invalidRegistration
        }
    }

    /// Install during runtime binding only. The evaluator must compare both
    /// parts of the subject with the stored reference (see matches).
    /// Throw on operational failure to deny this check without revocation.
    /// Returning false means the fact no longer holds and ends contracts
    /// requiring it for this subject. Keep the handle private to the source.
    @discardableResult
    public final func registerAdmissionFact(
        name: String, keypath: String? = nil,
        evaluate: @escaping @Sendable (VerifiedAdmissionSubject) async throws -> Bool
    ) async throws -> AdmissionFactHandle {
        let path = keypath ?? "admission.\(name)"
        guard Self.validAdmissionComponent(name), admissionPaths[name] == nil else {
            throw AdmissionFactError.invalidRegistration
        }
        try await requireAvailableAdmissionPath(path)
        await registerExploreContract(
            requester: owner, key: path, method: .get, input: .null,
            returns: ExploreContract.schema(type: "bool"),
            description: .string("Only for a proven subject during agreement evaluation.")
        )
        await addInterceptForGet(requester: owner, key: path) { [weak self] key, requester in
            guard let self, key == path, let lookup = Self.admissionLookup,
                  lookup.consume(on: self, key: key, requester: requester) else {
                throw FlowError.denied
            }
            // Evaluators and tasks they create cannot reuse this lookup.
            let answer = try await Self.$admissionLookup.withValue(nil) {
                try await evaluate(lookup.subject)
            }
            lookup.record(answer)
            return .bool(answer)
        }
        let handle = AdmissionFactHandle(path: path)
        admissionTemplateLock.withLock { admissionHandles[name] = handle }
        admissionPaths[name] = path
        return handle
    }

    private func admissionFactName(_ condition: any Condition) -> String? {
        guard let lookup = condition as? LookupCondition, case .bool(true) = lookup.expectedValue else {
            return nil
        }
        return admissionPaths.first { lookup.keypath == "target.\($0.value)" }?.key
    }

    public final func registerAdmissionFactSelection(keypath: String) async throws {
        try await requireAvailableAdmissionPath(keypath)
        let list = ExploreContract.listSchema(item: ExploreContract.schema(type: "string"))
        let response = ExploreContract.oneOfSchema(options: [list, ExploreContract.schema(type: "string")])
        await registerGet(key: keypath, owner: owner, returns: response, permissions: ["r---"],
                          description: .string("Owner only. Lists the selected admission facts.")) { [weak self] requester in
            guard let self, let names = try? await self.admissionFacts(requester: requester) else {
                return .string("denied")
            }
            return .list(names.map(ValueType.string))
        }
        await registerSet(key: keypath, owner: owner, input: list, returns: response, permissions: ["-w--"],
                          description: .string("Owner only. Selects registered admission facts.")) { [weak self] requester, payload in
            guard let self else { return .string("failure") }
            do {
                try await self.requireAdmissionOwner(requester)
                guard case let .list(values) = payload else { throw AdmissionFactError.unknownFact }
                let names = try values.map { value -> String in
                    guard case let .string(name) = value else { throw AdmissionFactError.unknownFact }
                    return name
                }
                let selected = try self.applyAdmissionFacts(names)
                return .list(selected.map(ValueType.string))
            } catch AdmissionFactError.unknownFact {
                return .string("error: admission conditions must be a list of \(self.admissionPaths.keys.sorted())")
            } catch AdmissionFactError.ownerProofRequired {
                return .string("denied")
            }
        }
        admissionSelectionPaths.insert(keypath)
    }

    private func requireAdmissionOwner(_ requester: Identity) async throws {
        try await ensureRuntimeReady()
        guard !CellBase.debugValidateAccessForEverything,
              owner.referencesSameSigningIdentity(as: requester),
              await proveSigningIdentity(requester, against: owner) else {
            throw AdmissionFactError.ownerProofRequired
        }
    }

    public final func admissionFacts(requester: Identity) async throws -> [String] {
        try await requireAdmissionOwner(requester)
        return admissionTemplateLock.withLock {
            agreementTemplate.conditions.compactMap(admissionFactName)
        }
    }

    public final func setAdmissionFacts(_ names: [String], requester: Identity) async throws {
        try await requireAdmissionOwner(requester)
        _ = try applyAdmissionFacts(names)
    }

    private func applyAdmissionFacts(_ names: [String]) throws -> [String] {
        admissionTemplateLock.lock()
        defer { admissionTemplateLock.unlock() }
        var seen = Set<String>()
        let unique = names.filter { seen.insert($0).inserted }
        let selected: [any Condition] = try unique.map { name in
            guard let path = admissionPaths[name] else { throw AdmissionFactError.unknownFact }
            return LookupCondition(keypath: "target.\(path)", expectedValue: .bool(true))
        }
        var conditions = agreementTemplate.conditions
        if replacesDefaultGrantOnAdmissionSelection || persistedAuthorizationSnapshot().group != nil,
           conditions.count == 1, conditions.first is GrantCondition,
           conditionsMatchTemplate(conditions, [GrantCondition()]) {
            conditions.removeAll()
        } else {
            conditions.removeAll { admissionFactName($0) != nil }
        }
        conditions.append(contentsOf: selected)
        agreementTemplate.conditions = conditions
        admissionSelectionRevision += 1
        if agreementAdmissionPolicy != .ownerPublishedRead {
            if !selected.isEmpty {
                agreementAdmissionPolicy = .automaticWhenConditionsMet
            } else if !conditions.contains(where: isAuthorizationEnforcingCondition) {
                agreementAdmissionPolicy = .ownerApprovalRequired
            }
        }
        return unique
    }
}

// MARK: - Cell-local group invitations

extension GeneralCell: InvitableGroupProtocol {
    private static let groupCommands = ["group.invite", "group.revokeInvitation", "group.removeMember"]
    private static let invitationPath = "group.admission.invited"

    public static var groupInvitationCondition: LookupCondition {
        LookupCondition(keypath: "target.\(invitationPath)", expectedValue: .bool(true))
    }

    private func isGroupInvitationCondition(_ condition: any Condition) -> Bool {
        guard let lookup = condition as? LookupCondition, case .bool(true) = lookup.expectedValue else { return false }
        return lookup.keypath == "target.\(Self.invitationPath)"
    }

    private func groupInvitation(for identity: Identity, in snapshot: GeneralAuditor.AuthorizationSnapshot) -> GroupInvitation? {
        guard let fingerprint = identity.signingPublicKeyFingerprint else { return nil }
        return snapshot.group?.invitation(cell: uuid, uuid: identity.uuid, fingerprint: fingerprint)
    }

    /// Install during binding on both new and decoded cells. Selection belongs
    /// to the template. Binding never changes the owner's saved conditions.
    public final func enableGroupInvitations() async throws {
        for path in Self.groupCommands { try await requireAvailableAdmissionPath(path) }
        try await registerAdmissionFact(name: "invited", keypath: Self.invitationPath) { [weak self] subject in
            guard let self,
                  let invitation = self.persistedAuthorizationSnapshot().group?.invitation(
                    cell: self.uuid, uuid: subject.uuid, fingerprint: subject.signingKeyFingerprint
                  ) else { return false }
            // Expiry closes first entry only. Do not report a lapse.
            if !subject.checkingInstalledContract, !subject.renewingInstalledContract,
               !invitation.permitsAdmission(at: self.authorizationClock()) { throw FlowError.denied }
            return true
        }
        await registerGroupCommands()
        admissionSelectionPaths.formUnion(Self.groupCommands)
        if persistedAuthorizationSnapshot().group == nil {
            await updateGroup(on: auditor) { _ in }
        }
    }

    private func requireGroupOwner(_ requester: Identity) async throws {
        try await requireAdmissionOwner(requester)
        guard admissionPaths["invited"] == Self.invitationPath, persistedAuthorizationSnapshot().group != nil else {
            throw AdmissionFactError.invalidRegistration
        }
    }

    private func updateGroup(on auditor: isolated GeneralAuditor, _ change: (inout GeneralAuditor.GroupState) -> Void) {
        admissionTemplateLock.withLock {
            applyPersistedAuthorizationSnapshot(auditor.changeGroup(restoring: persistedAuthorizationSnapshot(), change))
        }
    }

    // Commit a signed delivery and its deadline together. Compare the exact
    // decision observed before signing so a late result cannot renew a removal.
    final func commitInvitationDelivery(_ invitation: GroupInvitation, expiresAt: Date, requester: Identity,
                                        _ change: (AdmissionFactLapseReporter) -> Bool) async throws {
        try await requireGroupOwner(requester)
        let (_, affected) = await applyInvitationDelivery(invitation, expiresAt: expiresAt, change, on: auditor)
        if !affected.isEmpty {
            await didChangeAuthorizationMembership()
            await feedAuthorizations.revalidate(lapsedSubjects: affected)
        }
    }

    private func applyInvitationDelivery(
        _ invitation: GroupInvitation, expiresAt: Date, _ change: (AdmissionFactLapseReporter) -> Bool,
        on auditor: isolated GeneralAuditor
    ) -> (Bool, Set<FeedAuthorizationRegistry.Subject>) {
        admissionTemplateLock.withLock {
            guard localGroupInvitations.contains(invitation) else { return (false, []) }
            let result = applyFactChanges(change, on: auditor)
            if result.0 {
                updateGroup(on: auditor) { state in
                    guard let index = state.invitations.firstIndex(of: invitation) else { return }
                    state.invitations[index] = GroupInvitation(
                        id: invitation.id, cellUUID: invitation.cellUUID, subjectUUID: invitation.subjectUUID,
                        signingKeyFingerprint: invitation.signingKeyFingerprint, expiresAt: expiresAt
                    )
                }
            }
            return result
        }
    }

    @discardableResult
    public final func invite(_ subject: Identity, expiresAt: Date?, requester: Identity) async throws -> GroupInvitation {
        let principal = subject.publicIdentitySnapshot()
        guard let key = principal.signingPublicKeyFingerprint else { throw FlowError.denied }
        return try await issueInvitation(uuid: principal.uuid, fingerprint: key, expiresAt: expiresAt, requester: requester)
    }

    private func issueInvitation(uuid subjectUUID: String, fingerprint key: String,
                                 expiresAt: Date?, requester: Identity) async throws -> GroupInvitation {
        try await requireGroupOwner(requester)
        guard !subjectUUID.isEmpty, !key.isEmpty, subjectUUID != owner.uuid,
              expiresAt?.timeIntervalSince1970.isFinite != false else { throw FlowError.denied }
        let invitation = GroupInvitation(id: UUID().uuidString, cellUUID: uuid, subjectUUID: subjectUUID,
                                         signingKeyFingerprint: key, expiresAt: expiresAt)
        await updateGroup(on: auditor) { state in
            state.invitations.removeAll { $0.subjectUUID == subjectUUID && $0.signingKeyFingerprint == key }
            state.invitations.append(invitation)
        }
        return invitation
    }

    public final func revokeInvitation(id: String, requester: Identity) async throws {
        try await requireGroupOwner(requester)
        if isUnstored(.invitation(id)) {
            return try await storeWithdrawnAccess(.invitation(id))
        }
        let invitation = try await revokeCurrentInvitation(id: id, on: auditor)
        try await finishRemoval(uuid: invitation.subjectUUID, fingerprint: invitation.signingKeyFingerprint, withdrawal: .invitation(id))
    }

    private func revokeCurrentInvitation(id: String, on auditor: isolated GeneralAuditor) throws -> GroupInvitation {
        try admissionTemplateLock.withLock {
            guard let invitation = persistedAuthorizationSnapshot().group?.invitations.first(where: {
                $0.id == id && $0.cellUUID == uuid
            }) else { throw FlowError.denied }
            // Withdrawal ends only agreements that require this fact. A stale
            // invitation ID cannot revoke a later invitation to the same key.
            let snapshot = auditor.revokeInvitation(invitation, paths: ["target.\(Self.invitationPath)"] + legacyInvitationPaths,
                revokedAt: authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
                restoring: persistedAuthorizationSnapshot())
            applyPersistedAuthorizationSnapshot(snapshot)
            noteUnstored(.invitation(id), revision: snapshot.revision)
            didWithdrawGroupAccess(uuid: invitation.subjectUUID, fingerprint: invitation.signingKeyFingerprint,
                                   invitationID: invitation.id)
            return invitation
        }
    }

    public final func removeMember(uuid: String, signingKeyFingerprint: String?, requester: Identity) async throws {
        try await requireGroupOwner(requester)
        guard !uuid.isEmpty, signingKeyFingerprint?.isEmpty != true else { throw FlowError.denied }
        await removeAuthorization(uuid: uuid, fingerprint: signingKeyFingerprint, on: auditor)
        try await finishRemoval(uuid: uuid, fingerprint: signingKeyFingerprint)
    }

    private func removeAuthorization(uuid: String, fingerprint: String?, on auditor: isolated GeneralAuditor) {
        admissionTemplateLock.withLock {
            let snapshot = auditor.removeAuthorization(subjectUUID: uuid, fingerprint: fingerprint,
                revokedAt: authorizationClock().timeIntervalSince1970 + Self.externalAdmissionClockTolerance,
                restoring: persistedAuthorizationSnapshot())
            applyPersistedAuthorizationSnapshot(snapshot)
            if snapshot.group != nil {
                didWithdrawGroupAccess(uuid: uuid, fingerprint: fingerprint, invitationID: nil)
            }
        }
    }

    private struct GroupFeedBoundary: Equatable {
        let uuidCutoff: TimeInterval?
        let keyCutoff: TimeInterval?
        let factCutoff: TimeInterval?
    }

    private func groupFeedBoundary(for identity: Identity) -> GroupFeedBoundary? {
        let snapshot = persistedAuthorizationSnapshot()
        guard let group = snapshot.group, identity.uuid != owner.uuid,
              let scope = AdmissionFactScope(identity, path: "target.\(Self.invitationPath)") else { return nil }
        return GroupFeedBoundary(uuidCutoff: snapshot.revokedBefore[scope.uuid],
                                 keyCutoff: group.revokedKeys[scope.uuid]?[scope.fingerprint],
                                 factCutoff: snapshot.factCutoffs[scope])
    }

    private func finishRemoval(uuid: String, fingerprint: String?, withdrawal: UnstoredWithdrawals.Withdrawal? = nil) async throws {
        await didChangeAuthorizationMembership()
        if let fingerprint {
            await feedAuthorizations.revalidate(lapsedSubjects: [.init(uuid: uuid, signingKeyFingerprint: fingerprint)])
        } else {
            await feedAuthorizations.revalidate(subjectUUID: uuid)
        }
        try await storeWithdrawnAccess(withdrawal)
    }

    /// Runs a write of this Cell. When it succeeds, the withdrawals in what was
    /// encoded are stored, whoever asked for the write. The storage may encode on
    /// another thread. Writes of the same Cell must not overlap.
    func trackingStoredWithdrawals(_ write: () throws -> Void) throws {
        unstoredWithdrawalsLock.withLock { unstoredWithdrawals.writeBegins() }
        let result = Result { try write() }
        unstoredWithdrawalsLock.withLock { unstoredWithdrawals.writeEnds(succeeded: (try? result.get()) != nil) }
        try result.get()
    }

    private func noteUnstored(_ withdrawal: UnstoredWithdrawals.Withdrawal, revision: Int) {
        guard persistancy == .persistant else { return }
        unstoredWithdrawalsLock.withLock { unstoredWithdrawals.note(withdrawal, revision: revision) }
    }

    private func isUnstored(_ withdrawal: UnstoredWithdrawals.Withdrawal) -> Bool {
        unstoredWithdrawalsLock.withLock { unstoredWithdrawals.contains(withdrawal) }
    }

    /// Access the owner has withdrawn must not come back when the Cell is next
    /// read from disk. It has already ended in memory when this throws. A
    /// `withdrawal` counts as stored as soon as any write has included it, and
    /// can be repeated until then.
    private func storeWithdrawnAccess(_ withdrawal: UnstoredWithdrawals.Withdrawal?) async throws {
        guard persistancy == .persistant else { return }
        let revision = persistedAuthorizationSnapshot().revision
        var isStored: Bool
        if CellBase.typedCellUtility == nil, (CellBase.defaultCellResolver as? CellResolver)?.tcUtility == nil {
            isStored = true // Nothing is ever stored here, so nothing can come back.
        } else if let resolver = CellBase.defaultCellResolver as? CellResolver {
            isStored = await resolver.storeWithdrawnAccess(of: self)
        } else if case .missing? = CellBase.typedCellUtility?.loadTypedEmitCellResult(with: uuid) {
            isStored = true
        } else {
            isStored = false
        }
        if isStored {
            unstoredWithdrawalsLock.withLock { unstoredWithdrawals.areStored(through: revision) }
        } else if let withdrawal {
            isStored = isUnstored(withdrawal) == false
        }
        guard isStored else {
            CellBase.diagnosticLog("Withdrawn access is not stored for Cell \(uuid)", domain: .lifecycle)
            throw CellSetupError.persistedCellUnavailable
        }
    }

    private func registerGroupCommands() async {
        let string = ExploreContract.schema(type: "string")
        let bool = ExploreContract.schema(type: "bool")
        let input = ExploreContract.objectSchema(properties: [
            "subjectUUID": string, "signingKeyFingerprint": string,
            "expiresAt": ExploreContract.schema(type: "string", description: "ISO 8601")
        ], requiredKeys: ["subjectUUID", "signingKeyFingerprint"])
        let receipt = ExploreContract.objectSchema(properties: [
            "id": string, "cellUUID": string, "subjectUUID": string, "signingKeyFingerprint": string, "expiresAt": string
        ], requiredKeys: ["id", "cellUUID", "subjectUUID", "signingKeyFingerprint"])
        await registerSet(key: "group.invite", owner: owner, input: input, returns: receipt, permissions: ["-w--"],
                          description: .string("Owner only. Invite one public signing identity.")) { [weak self] requester, value in
            guard let self, case let .object(fields) = value,
                  case let .string(subject)? = fields["subjectUUID"],
                  case let .string(key)? = fields["signingKeyFingerprint"],
                  fields.keys.allSatisfy({ ["subjectUUID", "signingKeyFingerprint", "expiresAt"].contains($0) })
            else { throw FlowError.denied }
            let expiry: Date?
            if let raw = fields["expiresAt"] {
                guard case let .string(date) = raw, let parsed = ISO8601DateFormatter().date(from: date) else {
                    throw FlowError.denied
                }
                expiry = parsed
            } else { expiry = nil }
            let invitation = try await self.issueInvitation(uuid: subject, fingerprint: key,
                                                            expiresAt: expiry, requester: requester)
            var result: Object = ["id": .string(invitation.id), "cellUUID": .string(invitation.cellUUID),
                "subjectUUID": .string(invitation.subjectUUID), "signingKeyFingerprint": .string(invitation.signingKeyFingerprint)]
            if let expiry { result["expiresAt"] = .string(ISO8601DateFormatter().string(from: expiry)) }
            return .object(result)
        }
        await registerSet(key: "group.revokeInvitation", owner: owner, input: string, returns: bool, permissions: ["-w--"],
                          description: .string("Owner only. Withdraw an invitation by ID.")) { [weak self] requester, value in
            guard let self, case let .string(id) = value else { throw FlowError.denied }
            try await self.revokeInvitation(id: id, requester: requester)
            return .bool(true)
        }
        let removal = ExploreContract.objectSchema(properties: ["uuid": string, "signingKeyFingerprint": string],
                                                   requiredKeys: ["uuid"])
        await registerSet(key: "group.removeMember", owner: owner, input: removal, returns: bool, permissions: ["-w--"],
                          description: .string("Owner only. Omit fingerprint to remove every key.")) { [weak self] requester, value in
            guard let self, case let .object(fields) = value, case let .string(uuid)? = fields["uuid"],
                  fields.keys.allSatisfy({ $0 == "uuid" || $0 == "signingKeyFingerprint" }) else { throw FlowError.denied }
            let key = ExploreContract.string(from: fields["signingKeyFingerprint"])
            guard fields["signingKeyFingerprint"] == nil || key != nil else { throw FlowError.denied }
            try await self.removeMember(uuid: uuid, signingKeyFingerprint: key, requester: requester)
            return .bool(true)
        }
    }
}
