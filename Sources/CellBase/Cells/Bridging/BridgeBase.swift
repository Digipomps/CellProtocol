// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  File.swift
//  
//
//  Created by Kjetil Hustveit on 07/12/2022.
//

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

private func bridgeLog(_ message: @autoclosure () -> String) {
    CellBase.diagnosticLog(message(), domain: .bridge)
}

public enum BridgeOperationError: Error, Equatable {
    case unsupportedOperation(String)
}

public class BridgeBase: BridgeProtocol, Emit, BridgeDelegateProtocol {
    typealias ConnectPromise = (Result<ConnectState, Error>) -> Void
    typealias ContractPromise = (Result<AgreementState, Error>) -> Void
    private typealias ValuePromise = (Result<ValueType, Error>) -> Void
    private struct RPCReply<Output> {
        let session: BridgeChannelSession
        let promise: (Result<Output, Error>) -> Void
    }
    private var setReplies = [Int: RPCReply<SetValueResponse>]()
    private var descriptionReplies = [Int: RPCReply<Bool>]()
    // Captured per invocation; deterministic timeout tests do not change live requests.
    var rpcReplyTimeoutSeconds = 30
    private typealias SignPromise = (Result<Data, Error>) -> Void
    private struct SignRequest {
        var promise: SignPromise
        var identity: Identity
        var messageData: Data
        var cleanupTask: Task<Void, Never>?
    }
    
    
    
    
    
    public var cellScope: CellUsageScope
    public var persistancy: Persistancy
    
    // WebSocket response callbacks may overlap. Retain and replace description
    // fields under one lock; locking only configure would still race readers.
    private struct DescriptionState {
        var uuid = UUID().uuidString
        var agreementTemplate: Agreement
        var identityDomain: String
        var name: String?
        var feedProperties: FeedProperties?
        /// Set only by the peer's own description of the Cell behind this bridge.
        var describedOwner: Identity?
        var described = false
    }
    private let descriptionStateLock = NSLock()
    private var descriptionState: DescriptionState

    /// The concrete Cell and owner named by the peer's description; nil until
    /// a description has been received on this bridge.
    var describedProofTarget: (scope: BridgeIdentityProofScope, owner: Identity?)? {
        withDescriptionStateLock {
            guard descriptionState.described else { return nil }
            return (BridgeIdentityProofScope(domain: descriptionState.identityDomain, resource: descriptionState.uuid),
                    descriptionState.describedOwner)
        }
    }

    public var uuid: String {
        get { withDescriptionStateLock { descriptionState.uuid } }
        set { withDescriptionStateLock { descriptionState.uuid = newValue } }
    }
    public var agreementTemplate: Agreement {
        get { withDescriptionStateLock { descriptionState.agreementTemplate } }
        set { withDescriptionStateLock { descriptionState.agreementTemplate = newValue } }
    }
    public var identityDomain: String {
        get { withDescriptionStateLock { descriptionState.identityDomain } }
        set { withDescriptionStateLock { descriptionState.identityDomain = newValue } }
    }
    
    var members: [Identity] = [Identity]()
    var experiences: [CellConfiguration]?
    var owner: Identity?
    var name: String? {
        get { withDescriptionStateLock { descriptionState.name } }
        set { withDescriptionStateLock { descriptionState.name = newValue } }
    }
    var publisherUuid: String?
    
    private var connectCancellable: AnyCancellable?
    private var feedCancellable: AnyCancellable?
    private var outboundFeedStartTask: Task<Void, Error>?
    private var outboundFeedCommandID: Int?
    private var outboundFeedRequester: Identity?
    private var queuedFeedDeliveries = 0
    private var feedAdmissionPending = false
    private var inboundFeedCommandID: Int?
    private var inboundFeedRequester: Identity?
    private var localFeedSubscriberCount = 0
    // G5: cids of description requests that ended unanswered (bounded FIFO).
    private var retiredDescriptionCIDs: Set<Int> = []
    private var retiredDescriptionOrder: [Int] = []
    private func retireDescriptionCID(_ cid: Int) {
        guard retiredDescriptionCIDs.insert(cid).inserted else { return }
        retiredDescriptionOrder.append(cid)
        if retiredDescriptionOrder.count > 256 { retiredDescriptionCIDs.remove(retiredDescriptionOrder.removeFirst()) }
    }
    // G1: elements of an outbound feed that arrive before the first local
    // subscriber has attached (for example inline inside the .feed send).
    private var feedAwaitingFirstSubscriber = false
    private var pendingFeedElements: [FlowElement] = []
    private var pendingFeedOverflow = false
    static let maximumPendingFeedElements = 64
    private var connectPublisher: PassthroughSubject<ConnectState, Error>?
    private var feedPublisher2 = PassthroughSubject<FlowElement, Error>()
    
    private var valueForKeyCancellables = [String : AnyCancellable]()
    private var setValueForKeyCancellables = [String : AnyCancellable]()
    private var addContractCancellables = [String : AnyCancellable]()
    
    private var keysCancellables = [String : AnyCancellable]()
    private var typeForKeyCancellables = [String : AnyCancellable]()
    
    private var connectCallbackDataPublishers = [Int: PassthroughSubject<ConnectState, Error>]()
    private var connectCallbackPromises = [Int: ConnectPromise]()
    private var connectCallbackCancellable: AnyCancellable?

    private var contractCallbackDataPublishers = [Int: PassthroughSubject<AgreementState, Error>]()
    private var contractCallbackPromises = [Int: ContractPromise]()
    private var contractCallbackCancellable: AnyCancellable?
    
    private var stateCallbackDataPublisher: PassthroughSubject<ValueType, Error>?
    private var stateCallbackCancellable: AnyCancellable?
    
    private var flowElementCallbackDataPublisher = PassthroughSubject<FlowElement, Error>()
    private var flowElementCallbackCancellable: AnyCancellable?
    
//
    private var setValueForKeyCallbackDataPublishers = [String: PassthroughSubject<SetValueState, Error>]()
    private var setValueForKeyCallbackCancellables = [String : AnyCancellable]()
    
    
    
    private var valuePromises = [Int: ValuePromise]()
    
//    private var valueForKeypathCallbackDataPublishers = [String: PassthroughSubject<ValueType, Error>]()
//    private var valueForKeypathCallbackCancellables = [String : AnyCancellable]()
    
    
    private var subscribeFeedCallBackPublishers = [String: PassthroughSubject<ValueType, Error>]()
    
    //Publishers and cancellables for keys
    private var keysCallbackDataPublishers = [String: PassthroughSubject<ValueType, Error>]()
    private var keysCallbackCancellables = [String : AnyCancellable]()
    
    private var signCallbackRequests = [Int: SignRequest]()
    private var signCallbackDataPublisher: PassthroughSubject<Data, Error>?
    private var signCallbackCancellable: AnyCancellable?
    
    //Publisher and cancellables for getting connection statuses
    private var attachedStatusPublisher: PassthroughSubject<ConnectionStatus, Error>?
    private var attachedStatusCallbackCancellable: AnyCancellable?
    
    private var attachedStatusesPublisher: PassthroughSubject<[ConnectionStatus], Error>?
    private var attachedStatusesCallbackCancellable: AnyCancellable?
    

    private var loadPublisherCancellable: AnyCancellable?
    
    // Retains a readiness signal that lands between the locked check and the
    // subscription in ready(timeout:) (loopback D239). Not CurrentValueSubject:
    // OpenCombine drops a failure, or traps, when it arrives mid-subscription.
    private var readiness = BridgeBase.pendingReadiness()
    private static func pendingReadiness() -> (signal: SynchronizedFuture<Void>, resolve: SynchronizedFuture<Void>.Promise) {
        var resolve: SynchronizedFuture<Void>.Promise!
        let signal = SynchronizedFuture<Void> { resolve = $0 }
        return (signal, resolve)
    }
    private var readyValue = false
    private var ready: Bool {
        get { connectionStateLock.withLock { readyValue } }
        set { connectionStateLock.withLock { readyValue = newValue } }
    }
    var signRequestTimeoutNanoseconds: UInt64 = 30_000_000_000
//    private var readyPublisher = Just<Bool>(<#Bool#>)
    private var feedActiveValue = false
    var feedActive: Bool {
        get { connectionStateLock.withLock { feedActiveValue } }
        set { connectionStateLock.withLock { feedActiveValue = newValue } }
    }
    var pendingFeedDeliveries: Int { withCallbackStateLock { queuedFeedDeliveries } }
    let auditor: BridgeBaseAuditor
    // Deterministic seam after the initial lookup, before atomic consumption.
    var afterResponseLookup: (@Sendable (BridgeCommand) async -> Void)?
    
    var feedEndpoint : URL?
    var feedProperties: FeedProperties? {
        get { withDescriptionStateLock { descriptionState.feedProperties } }
        set { withDescriptionStateLock { descriptionState.feedProperties = newValue } }
    }
    private let connectionStateLock: NSRecursiveLock
    private var transportValue: BridgeTransportProtocol?
    private var channelSessionValue: BridgeChannelSession?
    var transport: BridgeTransportProtocol? {
        get { connectionStateLock.withLock { transportValue } }
        set { connectionStateLock.withLock { transportValue = newValue } }
    }
    private var channelSession: BridgeChannelSession? {
        get { connectionStateLock.withLock { channelSessionValue } }
        set { connectionStateLock.withLock { channelSessionValue = newValue } }
    }
    var emitCellAtEndpoint: Emit?
    private var inboundEmitCellCache = [String: Emit]()
    private var inboundPublisherLookupIdentity: Identity?
    private var callbackStateLock: NSRecursiveLock { connectionStateLock }
    private let identityProofAuthorization: BridgeIdentityProofAuthorization

    // MARK: Terminal retirement (loopback lifecycle on main's lifecycle lock)
    // One lock: retirement, callback admission, owned work and the channel
    // generation are decided under connectionStateLock. close(requester:) keeps
    // main's non-terminal meaning; retirement is the separate, terminal path.
    private let retirementWork: BridgeRetirementWork
    private var retired = false
    private var retirementFinished = false
    private var retirementTask: Task<Void, Never>?
    public var isRetired: Bool { connectionStateLock.withLock { retired } }
    public var isFullyRetired: Bool { connectionStateLock.withLock { retirementFinished } }
    /// Admitted owned work that has not yet returned (used to keep a closed
    /// multiplex channel charged only while something is actually running).
    var hasOutstandingOwnedWork: Bool { retirementWork.outstandingCount > 0 }

    // Bounded inbound requester cache (loopback D237). Saturation only skips
    // memoization; every miss still asks the authoritative resolver.
    private var inboundCacheBytes = 0
    private let inboundCacheMaximumCount = 128
    private let inboundCacheMaximumBytes = 64 * 1024
    // Test seams, installed before concurrent use.
    var inboundCacheAccessObserver: (() -> Void)?
    var inboundResolutionObserver: (() async -> Void)?
    var beforeReadySubscription: (() async -> Void)?
    var beforeTransportInstallation: (@Sendable () async -> Void)?
    var inboundCacheSnapshot: (count: Int, bytes: Int) {
        connectionStateLock.withLock { inboundCacheAccessObserver?(); return (inboundEmitCellCache.count, inboundCacheBytes) }
    }

    // One aggregate budget for every retained reply/callback record (loopback D237).
    static let maximumCallbackRecords = 128
    static let maximumCallbackBytes = 64 * 1024
    private var callbackRegistryUsage: (count: Int, bytes: Int) {
        let count = valuePromises.count + setReplies.count + descriptionReplies.count
            + connectCallbackDataPublishers.count + connectCallbackPromises.count
            + contractCallbackDataPublishers.count + contractCallbackPromises.count
            + signCallbackRequests.count
        let bytes = signCallbackRequests.values.reduce(0) { $0 + $1.messageData.count }
        return (count, bytes)
    }
    private func canStoreCallback(bytes: Int) -> Bool {
        let usage = callbackRegistryUsage
        return !retired && usage.count < Self.maximumCallbackRecords
            && bytes >= 0 && bytes <= Self.maximumCallbackBytes - usage.bytes
    }
    var callbackRegistrySnapshot: (count: Int, bytes: Int) { withCallbackStateLock { callbackRegistryUsage } }
    // Local clock/replay dependencies; configured before use by deterministic
    // lifecycle tests. No remote command can supply these values.
    var signingWallClock: @Sendable () -> Date = { Date() }
    var signingMonotonic: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var consumeSigningChallenge: @Sendable (IdentitySigningChallenge, Date) async -> CellSecurityReplayDecision = { challenge, now in
        await CellBase.signingChallengeReplayStore?.consume(challenge, now: now) ?? .accepted
    }
    
    
    
    public init(_ config: Config) async throws {
        let lifecycleLock = NSRecursiveLock()
        connectionStateLock = lifecycleLock
        auditor = BridgeBaseAuditor(lock: lifecycleLock)
        retirementWork = BridgeRetirementWork(lock: lifecycleLock)
        identityProofAuthorization = BridgeIdentityProofAuthorization(owner: config.owner, scopes: config.identityProofScopes,
                                                                      ownNamedRequest: config.identityProofOwnNamedRequest,
                                                                      describedDomain: config.identityProofDescribedDomain)
        bridgeLog("Bridge base initialized")
        self.owner = config.owner
        
        let initialAgreement: Agreement
        if let configuredAgreement = config.agreementTemplate {
            initialAgreement = configuredAgreement
        } else {
            initialAgreement = await Agreement()
        }
        descriptionState = DescriptionState(
            uuid: config.uuid,
            agreementTemplate: initialAgreement,
            identityDomain: config.identityDomain
        )
        feedEndpoint = URL(string: "https://localhost/")
        self.transportValue = config.transport
        self.channelSessionValue = config.transport.channelSession
        self.inboundPublisherLookupIdentity = config.inboundPublisherLookupIdentity
        self.cellScope = .template // TODO: get from config's 
//        self.cellScope = config.cellRepresentation?.cellScope
        self.persistancy = .ephemeral
//        switch config.connection {
//        case .inbound(publisherUuid: let publisherUuid):
//            self.publisherUuid = publisherUuid
//            guard let resolver = CellBase.defaultCellResolver else {
//                throw BridgeError.resolverIsMissing
//            }
//            emitCellAtEndpoint = try await resolver.cellAtEndpoint(endpoint: "cell:///\(publisherUuid)", requester: nil) // requester == owner ???
//        case .outbound:
//            self.publisherUuid = nil
//            emitCellAtEndpoint = nil
//        }
    }
    
    public required init(owner: Identity) {
        let lifecycleLock = NSRecursiveLock()
        connectionStateLock = lifecycleLock
        auditor = BridgeBaseAuditor(lock: lifecycleLock)
        retirementWork = BridgeRetirementWork(lock: lifecycleLock)
        identityProofAuthorization = BridgeIdentityProofAuthorization(owner: owner)
        self.owner = owner
        descriptionState = DescriptionState(
            agreementTemplate: Agreement(owner: owner),
            identityDomain: "bridge" // Replaced when the remote description arrives.
        )
        cellScope = .template
        persistancy = .ephemeral
    }

    deinit {
        bridgeLog("Bridge Base deinited")
    }

    private func withCallbackStateLock<T>(_ block: () throws -> T) rethrows -> T {
        callbackStateLock.lock()
        defer { callbackStateLock.unlock() }
        return try block()
    }

    private func withDescriptionStateLock<T>(_ block: () throws -> T) rethrows -> T {
        descriptionStateLock.lock()
        defer { descriptionStateLock.unlock() }
        return try block()
    }

    private func takeValuePromise(for commandID: Int) -> ValuePromise? {
        withCallbackStateLock { valuePromises.removeValue(forKey: commandID) }
    }

    @discardableResult
    private func storeSignRequest(
        _ promise: @escaping SignPromise,
        identity: Identity,
        messageData: Data,
        for commandID: Int
    ) -> Bool {
        let timeoutNanoseconds = signRequestTimeoutNanoseconds
        let cleanupTask = retirementWork.submit { [weak self] in
            guard timeoutNanoseconds > 0 else { return }
            do {
                try await Task.sleep(nanoseconds: timeoutNanoseconds)
            } catch {
                return
            }
            guard let self else { return }
            guard let expiredRequest = self.takeSignRequest(for: commandID) else { return }
            self.auditor.removeBridgeCommand(for: commandID)
            expiredRequest.promise(.failure(BridgeError.timeout))
        }
        let admitted = withCallbackStateLock { () -> Bool in
            guard cleanupTask != nil, signCallbackRequests[commandID] == nil,
                  canStoreCallback(bytes: messageData.count) else { return false }
            signCallbackRequests[commandID] = SignRequest(
                promise: promise,
                identity: identity,
                messageData: messageData,
                cleanupTask: cleanupTask
            )
            return true
        }
        if !admitted { cleanupTask?.cancel(); promise(.failure(BridgeError.transportUnavailable)) }
        return admitted
    }

    @discardableResult
    func storeConnectPublisher(
        _ publisher: PassthroughSubject<ConnectState, Error>,
        for commandID: Int
    ) -> Bool {
        withCallbackStateLock {
            guard connectCallbackDataPublishers[commandID] == nil, canStoreCallback(bytes: 0) else { return false }
            connectCallbackDataPublishers[commandID] = publisher
            return true
        }
    }

    @discardableResult
    func storeConnectPromise(
        _ promise: @escaping ConnectPromise,
        for commandID: Int
    ) -> Bool {
        withCallbackStateLock {
            guard connectCallbackPromises[commandID] == nil, canStoreCallback(bytes: 0) else { return false }
            connectCallbackPromises[commandID] = promise
            return true
        }
    }

    private func takeConnectPublisher(
        for commandID: Int
    ) -> PassthroughSubject<ConnectState, Error>? {
        withCallbackStateLock {
            let publisher = connectCallbackDataPublishers[commandID]
            connectCallbackDataPublishers[commandID] = nil
            return publisher
        }
    }

    private func clearConnectPublisher(for commandID: Int) {
        withCallbackStateLock {
            connectCallbackDataPublishers[commandID] = nil
        }
    }

    private func takeConnectPromise(for commandID: Int) -> ConnectPromise? {
        withCallbackStateLock {
            let promise = connectCallbackPromises[commandID]
            connectCallbackPromises[commandID] = nil
            return promise
        }
    }

    private func clearConnectPromise(for commandID: Int) {
        withCallbackStateLock {
            connectCallbackPromises[commandID] = nil
        }
    }

    @discardableResult
    func storeContractPublisher(
        _ publisher: PassthroughSubject<AgreementState, Error>,
        for commandID: Int
    ) -> Bool {
        withCallbackStateLock {
            guard contractCallbackDataPublishers[commandID] == nil, canStoreCallback(bytes: 0) else { return false }
            contractCallbackDataPublishers[commandID] = publisher
            return true
        }
    }

    @discardableResult
    func storeContractPromise(
        _ promise: @escaping ContractPromise,
        for commandID: Int
    ) -> Bool {
        withCallbackStateLock {
            guard contractCallbackPromises[commandID] == nil, canStoreCallback(bytes: 0) else { return false }
            contractCallbackPromises[commandID] = promise
            return true
        }
    }

    private func takeContractPublisher(
        for commandID: Int
    ) -> PassthroughSubject<AgreementState, Error>? {
        withCallbackStateLock {
            let publisher = contractCallbackDataPublishers[commandID]
            contractCallbackDataPublishers[commandID] = nil
            return publisher
        }
    }

    private func clearContractPublisher(for commandID: Int) {
        withCallbackStateLock {
            contractCallbackDataPublishers[commandID] = nil
        }
    }

    private func takeContractPromise(for commandID: Int) -> ContractPromise? {
        withCallbackStateLock {
            let promise = contractCallbackPromises[commandID]
            contractCallbackPromises[commandID] = nil
            return promise
        }
    }

    private func clearContractPromise(for commandID: Int) {
        withCallbackStateLock {
            contractCallbackPromises[commandID] = nil
        }
    }

    private func takeSignRequest(for commandID: Int) -> SignRequest? {
        withCallbackStateLock {
            let request = signCallbackRequests[commandID]
            signCallbackRequests[commandID] = nil
            request?.cleanupTask?.cancel()
            return request
        }
    }

    private func takeSetValueStatePublisher(
        for requestedKey: String
    ) -> PassthroughSubject<SetValueState, Error>? {
        withCallbackStateLock {
            let publisher = setValueForKeyCallbackDataPublishers[requestedKey]
            setValueForKeyCallbackDataPublishers[requestedKey] = nil
            setValueForKeyCallbackCancellables[requestedKey] = nil
            return publisher
        }
    }
    
    public var hasAuthenticatedChannel: Bool {
        guard let channelSession else { return false }
        return (try? channelSession.check()) != nil
    }

    /// Explicit client initiation. Ends old streams and pending operations; never
    /// retries a write or subscription. A new physical connection proves a fresh
    /// generation, including when the former connection has already expired.
    public func renewAuthenticatedChannel(requester: Identity, using physical: BridgeTransportProtocol? = nil) async throws {
        guard let owner, owner.referencesSameSigningIdentity(as: requester),
              publisherUuid == nil, let current = transport as? BridgeChannelTransport else {
            throw BridgeChannelAuthentication.Failure.unavailable
        }
        let replacement = try await current.replacementForRenewal(using: physical)
        try await setTransport(replacement, connection: .outbound)
        guard let endpoint = replacement.session.endpoint else { throw BridgeChannelAuthentication.Failure.unavailable }
        try await replacement.setup(URL(string: endpoint.audience)!, identity: requester)
    }

    /// Called locally by the authenticated physical transport, never by a ready frame.
    public func activateAuthenticatedChannel() throws {
        try connectionStateLock.withLock {
            guard !retired else { throw BridgeError.transportUnavailable }
            guard let session = transportValue?.channelSession,
                  channelSessionValue == nil || session === channelSessionValue else {
                throw BridgeChannelAuthentication.Failure.unavailable
            }
            try session.check()
            channelSessionValue = session
            readyValue = true
            readiness.resolve(.success(()))
        }
    }

    public func ready() async throws {
        try await ready(timeout: 5)
    }

    public func ready(timeout: Int) async throws {
        let waiting = try connectionStateLock.withLock { () throws -> SynchronizedFuture<Void>? in
            guard !retired else { throw BridgeError.transportUnavailable }
            if readyValue {
                guard let session = channelSessionValue else { throw BridgeChannelAuthentication.Failure.closed }
                try session.check()
                return nil
            }
            return readiness.signal
        }
        guard let waiting else { return }
        await beforeReadySubscription?()
        try await waiting.getOneWithTimeout(timeout)
        try connectionStateLock.withLock {
            guard !retired else { throw BridgeError.transportUnavailable }
            guard waiting === readiness.signal, let session = channelSessionValue else {
                throw BridgeChannelAuthentication.Failure.staleGeneration
            }
            try session.check()
            readyValue = true
        }
    }
    public func setTransport(_ transport: BridgeTransportProtocol, connection: Connection) async throws {
        // Main's contract: a live bridge may replace its transport (the new
        // generation is proven later). After retirement every proposal is
        // refused, and a proposal the bridge does not own is closed.
        let refusal = connectionStateLock.withLock { () -> Bool? in
            guard retired else { return nil }
            return (transportValue as AnyObject?) !== (transport as AnyObject)
        }
        if let closeProposal = refusal {
            if closeProposal { await transport.close() }
            throw BridgeError.transportUnavailable
        }
        await beforeTransportInstallation?()
        if let previous = channelSession, previous !== transport.channelSession {
            await channelDidClose(previous)
        }
        try connectionStateLock.withLock {
            guard !retired else { throw BridgeError.transportUnavailable }
            retireFeedDelivery()
            channelSession = transport.channelSession
            identityProofAuthorization.reset()
            let previousFeedStartTask = withCallbackStateLock { () -> Task<Void, Error>? in
                let task = outboundFeedStartTask
                outboundFeedStartTask = nil
                outboundFeedCommandID = nil
                outboundFeedRequester = nil
                inboundFeedCommandID = nil
                inboundFeedRequester = nil
                localFeedSubscriberCount = 0
                feedActive = false
                feedAdmissionPending = false
                return task
            }
            previousFeedStartTask?.cancel()
            flowElementCallbackCancellable?.cancel()
            flowElementCallbackCancellable = nil
            feedCancellable?.cancel()
            feedCancellable = nil
            self.transport = transport
            ready = false
            readiness = Self.pendingReadiness()
            feedPublisher2 = PassthroughSubject<FlowElement, Error>()
            feedAwaitingFirstSubscriber = false; pendingFeedElements.removeAll(); pendingFeedOverflow = false
            flowElementCallbackDataPublisher = PassthroughSubject<FlowElement, Error>()
        
            switch connection {
            case .inbound(publisherUuid: let publisherUuid):
                self.publisherUuid = publisherUuid
                emitCellAtEndpoint = nil
                withCallbackStateLock { inboundEmitCellCache = [:]; inboundCacheBytes = 0 }
            case .outbound:
                self.publisherUuid = nil
                emitCellAtEndpoint = nil
                withCallbackStateLock { inboundEmitCellCache = [:]; inboundCacheBytes = 0 }
            }
        }
        transport.setDelegate(self)
    }
    
    func validateFeedPermission(identity: Identity) -> Bool {
        // Opportunity to abort querying over the net if we already know that it will be denied
        return true
    }
    
    
    public func flow(requester: Identity) async throws -> AnyPublisher<FlowElement, any Error> {
        guard validateFeedPermission(identity: requester) else {
            throw StreamState.denied
        }
        guard !isRetired else { throw BridgeError.transportUnavailable }
        try await ensureOutboundFeed(requester: requester)
        let (generation, publisher) = try withCallbackStateLock { () throws -> (BridgeChannelSession, PassthroughSubject<FlowElement, Error>) in
            guard !retired else { throw BridgeError.transportUnavailable }
            guard let generation = channelSessionValue else { throw BridgeChannelAuthentication.Failure.closed }
            try generation.check()
            return (generation, feedPublisher2)
        }
        let source = BridgeSubscriptionFirstPublisher(source: publisher)
            .handleEvents(
                receiveSubscription: { [weak self] _ in
                    self?.retainLocalFeedSubscriber(generation: generation)
                },
                receiveCompletion: { [weak self] _ in
                    self?.releaseLocalFeedSubscriber(generation: generation)
                },
                receiveCancel: { [weak self] in
                    self?.releaseLocalFeedSubscriber(generation: generation)
                }
            )
            .eraseToAnyPublisher()
        // G1: the start hook runs after the subscriber is attached, so
        // elements held since the .feed send are delivered, in order.
        return BridgeFeedSubscriptionPublisher(source: source) { [weak self] in
            self?.flushPendingFeedElements(generation: generation)
        }.eraseToAnyPublisher()
    }

    private func forwardOutboundFeedElement(_ element: FlowElement, generation: BridgeChannelSession,
                                            destination: PassthroughSubject<FlowElement, Error>) {
        let held = withCallbackStateLock { () -> Bool in
            guard feedAwaitingFirstSubscriber, generation === channelSessionValue else { return false }
            if pendingFeedElements.count < Self.maximumPendingFeedElements { pendingFeedElements.append(element) }
            else { pendingFeedOverflow = true }
            return true
        }
        if !held { destination.send(element) }
    }

    private func flushPendingFeedElements(generation: BridgeChannelSession) {
        while true {
            let next = withCallbackStateLock { () -> (batch: [FlowElement], overflow: Bool, destination: PassthroughSubject<FlowElement, Error>)? in
                guard feedAwaitingFirstSubscriber, generation === channelSessionValue else { return nil }
                if pendingFeedElements.isEmpty {
                    feedAwaitingFirstSubscriber = false
                    let overflow = pendingFeedOverflow
                    pendingFeedOverflow = false
                    return overflow ? ([], true, feedPublisher2) : nil
                }
                let batch = pendingFeedElements
                pendingFeedElements.removeAll()
                return (batch, false, feedPublisher2)
            }
            guard let next else { return }
            // Never call into Combine subscribers with the bridge lock held.
            next.batch.forEach { next.destination.send($0) }
            if next.overflow {
                next.destination.send(completion: .failure(BridgeChannelAuthentication.Failure.capacity))
                return
            }
        }
    }


    private func ensureOutboundFeed(requester: Identity) async throws {
        let generation = channelSession
        let task = withCallbackStateLock { () -> Task<Void, Error> in
            if let outboundFeedStartTask {
                return outboundFeedStartTask
            }
            // G2: the start (its .feed send) is owned bridge work and counts
            // against the owned-work quota. A refused admission is terminal:
            // retirement starts the physical finalizer instead of hanging.
            let box = RetainedFirstResult<Void>()
            let owned = retirementWork.submit { [weak self] in
                guard let self else { box.resolve(.failure(BridgeError.transportUnavailable)); return }
                do { try await self.startOutboundFeed(requester: requester); box.resolve(.success(())) }
                catch { box.resolve(.failure(error)) }
            }
            let newTask = Task<Void, Error> {
                try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                    box.attach { continuation.resume(with: $0) }
                }
            }
            if owned == nil {
                box.resolve(.failure(BridgeChannelAuthentication.Failure.capacity))
                if !retired { beginRetirement() }
            }
            outboundFeedStartTask = newTask
            return newTask
        }

        do {
            try await task.value
            try withCallbackStateLock {
                guard let generation, generation === channelSessionValue else { throw BridgeChannelAuthentication.Failure.staleGeneration }
                try generation.check()
            }
        } catch {
            withCallbackStateLock {
                guard generation === channelSessionValue else { return }
                outboundFeedStartTask = nil
                outboundFeedCommandID = nil
                outboundFeedRequester = nil
                feedActive = false
            }
            throw error
        }
    }

    private func startOutboundFeed(requester: Identity) async throws {
        guard let generation = channelSession else { throw BridgeChannelAuthentication.Failure.closed }
        let commandID = auditor.getNewCommandId()
        try withCallbackStateLock {
            guard generation === channelSessionValue else { throw BridgeChannelAuthentication.Failure.staleGeneration }
            try generation.check()
            let destination = feedPublisher2
            if localFeedSubscriberCount == 0 {
                feedAwaitingFirstSubscriber = true
                pendingFeedElements.removeAll(); pendingFeedOverflow = false
            }
            flowElementCallbackCancellable = flowElementCallbackDataPublisher
                .sink(receiveCompletion: { [weak self] _ in
                    self?.markOutboundFeedInactive(commandID: commandID)
                }, receiveValue: { [weak self] flowElement in
                    guard let self else { destination.send(flowElement); return }
                    self.forwardOutboundFeedElement(flowElement, generation: generation, destination: destination)
                })
        }

        do {
            try await sendCommandChecked(
                command: .feed,
                identity: requester,
                payload: nil,
                commandId: commandID,
                expectedSession: generation
            )
            try withCallbackStateLock {
                guard generation === channelSessionValue else { throw BridgeChannelAuthentication.Failure.staleGeneration }
                try generation.check()
                outboundFeedCommandID = commandID
                outboundFeedRequester = requester
                feedActive = true
            }
        } catch {
            withCallbackStateLock {
                if generation === channelSessionValue {
                    flowElementCallbackCancellable?.cancel()
                    flowElementCallbackCancellable = nil
                }
                auditor.removeBridgeCommand(for: commandID)
            }
            throw error
        }
    }

    private func markOutboundFeedInactive(commandID: Int) {
        identityProofAuthorization.complete(commandID)
        withCallbackStateLock {
            guard outboundFeedCommandID == commandID else { return }
            outboundFeedStartTask = nil
            outboundFeedCommandID = nil
            outboundFeedRequester = nil
            feedActive = false
        }
        retirementWork.submit { [weak self] in
            self?.auditor.removeBridgeCommand(for: commandID)
        }
    }

    private func retainLocalFeedSubscriber(generation: BridgeChannelSession) {
        withCallbackStateLock {
            guard generation === channelSessionValue else { return }
            localFeedSubscriberCount += 1
        }
    }

    private func releaseLocalFeedSubscriber(generation: BridgeChannelSession) {
        let feedToStop = withCallbackStateLock { () -> (Int, Identity, BridgeTransportProtocol?)? in
            guard generation === channelSessionValue, localFeedSubscriberCount > 0 else { return nil }
            localFeedSubscriberCount -= 1
            guard localFeedSubscriberCount == 0,
                  let commandID = outboundFeedCommandID,
                  let requester = outboundFeedRequester else {
                return nil
            }
            outboundFeedStartTask = nil
            outboundFeedCommandID = nil
            outboundFeedRequester = nil
            feedActive = false
            identityProofAuthorization.complete(commandID)
            auditor.removeBridgeCommand(for: commandID)
            flowElementCallbackCancellable?.cancel()
            flowElementCallbackCancellable = nil
            return (commandID, requester, transportValue)
        }
        guard let feedToStop else { return }
        retirementWork.submit { [weak self] in
            await self?.sendStopFeed(commandID: feedToStop.0, requester: feedToStop.1, using: feedToStop.2, generation: generation)
        }
    }

    private func sendStopFeed(commandID: Int, requester: Identity, using transport: BridgeTransportProtocol?, generation: BridgeChannelSession) async {
        guard (try? generation.check()) != nil else { return }
        defer { auditor.removeBridgeCommand(for: commandID) }
        let command = BridgeCommand(
            cmd: Command.stopFeed.rawValue,
            identity: requester,
            payload: .integer(commandID),
            cid: commandID
        )
        guard let data = try? JSONEncoder().encode(command), let transport else {
            return
        }
        do {
            try await transport.sendData(data)
        } catch {
            bridgeLog("Stopping remote feed failed with transport error: code=operation_failed")
        }
    }
    // Should this be moved to base?
    enum ConnectError: Error {
        case denied
        case cancelled
        case otherError
    }
    
    
    public func admit(context: ConnectContext) async -> ConnectState {
        if let identity = context.identity,
           let transport {
            let commandID = auditor.getNewCommandId()
            var registered = false
            let connectFuture = SynchronizedFuture<ConnectState> { promise in
                registered = self.storeConnectPromise(promise, for: commandID)
            }
            guard registered else { return .notConnected }
            do {
                try await sendCommandChecked(
                    command: .admit,
                    identity: identity,
                    payload: nil,
                    commandId: commandID
                )
            } catch {
                bridgeLog("Cloud Bridge connect setup failed with error: code=operation_failed")
                _ = transport
                clearConnectPromise(for: commandID)
                return .notConnected
            }
            do {
                let connectState = try await connectFuture.getOneWithTimeout(5)
                clearConnectPromise(for: commandID)
                return connectState
            } catch {
                bridgeLog("Cloud Bridge connect failed with error: code=operation_failed")
                clearConnectPromise(for: commandID)
            }
        }
        return .notConnected
    }

    
    public func connect(context: ConnectContext) -> AnyPublisher<ConnectState, Error> {
        bridgeLog("Cloud Bridge connect")
//        currentCommand = .connect
        let connectPublisher = PassthroughSubject<ConnectState, Error>()
        self.connectPublisher = connectPublisher
        
        let admitted = retirementWork.submit { [self] in
            if let identity = context.identity,
               let connectPublisher = self.connectPublisher
            {
                let commandID = self.auditor.getNewCommandId()
                let callbackPublisher = PassthroughSubject<ConnectState, Error>()
                guard self.storeConnectPublisher(callbackPublisher, for: commandID) else {
                    connectPublisher.send(completion: .failure(BridgeError.transportUnavailable))
                    return
                }
                self.connectCallbackCancellable = callbackPublisher
                    .handleEvents(receiveCancel: {
                        bridgeLog("Cancelled cloud bridge connect")
                        connectPublisher.send(completion: .failure(ConnectError.cancelled ))
                    })
                    .sink(receiveCompletion: {[weak self] completion in
                        bridgeLog("Connect callback publisher completed")
                        connectPublisher.send(completion: .finished)
                        self?.connectCallbackCancellable = nil
                    }, receiveValue: { connectState in
                        bridgeLog("Connection state: \(connectState)")
                        connectPublisher.send(connectState)
                    })
                do {
                    try await self.sendCommandChecked(
                        command: .admit,
                        identity: identity,
                        payload: nil,
                        commandId: commandID
                    )
                } catch {
                    connectPublisher.send(completion: .failure(error))
                    self.connectCallbackCancellable = nil
                    self.clearConnectPublisher(for: commandID)
                }
            }
        }
        if admitted == nil {
            // Replay the refusal to the subscriber that is attached after return.
            return Fail(error: BridgeError.transportUnavailable).eraseToAnyPublisher()
        }
        return connectPublisher.eraseToAnyPublisher()
    }
    
    public func close(requester: Identity) {
        let previous = connectionStateLock.withLock { () -> BridgeTransportProtocol? in
            let previous = transportValue
            // Retire the old waiters synchronously. A replacement installed before
            // physical close finishes must neither inherit them nor be cleared.
            failPendingChannelWork()
            channelSessionValue = nil
            transportValue = nil
            return previous
        }
        Task { await previous?.close() }
    }

    /// Terminal, owner-driven cleanup (loopback lifecycle). Synchronous and
    /// idempotent: refuses all later admission, fails every pending callback
    /// through main's failPendingChannelWork, and retires the auditor. It does
    /// not close a shared authenticated session (multiplex siblings stay live).
    public func requestRetirement() {
        connectionStateLock.withLock {
            let first = !retired
            retired = true
            retirementWork.requestStop()
            if first || !retirementFinished {
                failPendingChannelWork()
                feedPublisher2.send(completion: .failure(BridgeError.transportUnavailable))
                feedAwaitingFirstSubscriber = false; pendingFeedElements.removeAll(); pendingFeedOverflow = false
                localFeedSubscriberCount = 0
                outboundFeedStartTask = nil; outboundFeedCommandID = nil; outboundFeedRequester = nil
                feedAdmissionPending = false
                inboundEmitCellCache = [:]; inboundCacheBytes = 0
                channelSessionValue = nil
            }
            auditor.retire()
        }
    }

    private func retirementFinalizer() -> Task<Void, Never> {
        requestRetirement()
        return connectionStateLock.withLock {
            if let retirementTask { return retirementTask }
            let owned = transportValue
            let task = Task { [self] in
                // Physical close first: held sends may only return once I/O ends.
                await owned?.close()
                await retirementWork.finishStop()
                connectionStateLock.withLock {
                    if (transportValue as AnyObject?) === (owned as AnyObject?) { transportValue = nil }
                    emitCellAtEndpoint = nil
                    inboundPublisherLookupIdentity = nil
                    retirementFinished = true
                }
            }
            retirementTask = task
            return task
        }
    }

    /// External join only. Owned work (a frame handler or send) must call
    /// beginRetirement and return instead of joining itself.
    public func finishRetirement() async { await retirementFinalizer().value }
    /// Starts complete cleanup without joining it.
    public func beginRetirement() { _ = retirementFinalizer() }

    public func addAgreement(_ contract: Agreement, for identity: Identity) async throws -> AgreementState {
        var contractState = AgreementState.template
        let commandID = auditor.getNewCommandId()
        var registered = false
        let contractFuture = SynchronizedFuture<AgreementState> { promise in
            registered = self.storeContractPromise(promise, for: commandID)
        }
        guard registered else { throw BridgeError.transportUnavailable }
        do {
            try await sendCommandChecked(
                command: .agreement,
                identity: identity,
                payload: .agreementPayload(contract),
                commandId: commandID
            )
            contractState = try await contractFuture.getOneWithTimeout(5)
            clearContractPromise(for: commandID)
        } catch {
            clearContractPromise(for: commandID)
            throw error
        }
        return contractState
    }
    
    
    /// Same contract as a local `GeneralCell`: the remote cell verifies the
    /// owner signature, binding and template, and proves the subject's key
    /// through this bridge's signing channel before installing it.
    public func acceptExternallySignedAgreement(_ contract: Contract, for identity: Identity) async throws -> AgreementState {
        let reply = try await externallySignedRequest(.contract, payload: try JSONEncoder().encode(contract), identity: identity)
        guard case let .contractState(state) = reply else { throw ValueTypeError.unexpectedValueType }
        return state
    }

    public func acceptExternallySignedRevocation(_ revocation: ContractRevocation, requester: Identity) async throws -> Bool {
        let reply = try await externallySignedRequest(.revocation, payload: try JSONEncoder().encode(revocation), identity: requester)
        guard case let .bool(accepted) = reply else { throw ValueTypeError.unexpectedValueType }
        return accepted
    }

    /// The signed document travels as its JSON text in `&string`: every
    /// runtime decodes that losslessly in both wire codecs, which `data` is not.
    private func externallySignedRequest(_ command: Command, payload: Data, identity: Identity) async throws -> ValueType {
        guard let json = String(data: payload, encoding: .utf8) else { throw ValueTypeError.unexpectedValueType }
        let commandID = auditor.getNewCommandId()
        var registered = false
        let result = SynchronizedFuture<ValueType> { promise in
            self.withCallbackStateLock {
                guard self.canStoreCallback(bytes: 0) else { return }
                self.valuePromises[commandID] = promise
                registered = true
            }
        }
        guard registered else { throw BridgeError.transportUnavailable }
        defer {
            _ = takeValuePromise(for: commandID)
            auditor.removeBridgeCommand(for: commandID)
            identityProofAuthorization.complete(commandID)
        }
        try await sendCommandChecked(command: command, identity: identity, payload: .string(json), commandId: commandID)
        return try await result.getOneWithTimeout(rpcReplyTimeoutSeconds)
    }

    public func advertise(for requester: Identity) async throws -> AnyCell {
        _ = requester
        let description = withDescriptionStateLock { descriptionState }
        let publicOwner = self.owner?.publicIdentitySnapshot()
        let publicAgreement = try description.agreementTemplate.publicDescriptorSnapshot()
        return AnyCell(uuid: description.uuid, name: description.name ?? "CBCSP", contractTemplate: publicAgreement, owner: publicOwner, experiences: self.experiences, feedEndpoint: self.feedEndpoint, feedProperties: description.feedProperties, identityDomain: description.identityDomain)
    }
    
    public func state(requester: Identity) async throws -> ValueType {
        _ = requester
        throw BridgeOperationError.unsupportedOperation("state")
    }
    
    public func getOwner(requester: Identity) async throws -> Identity {
        _ = requester
        if let owner = self.owner {
            return owner.publicIdentitySnapshot()
        }
        throw BridgeError.noOwner
    }
    
    public func getEmitterWithUUID(_ uuid: String, requester: Identity) async -> (any Emit)? {
        return nil // This is tricky...
        
        /*
         var contractState = AgreementState.template
         self.contractCallbackDataPublisher = PassthroughSubject<AgreementState, Error>()
         if let contractCallbackDataPublisher = self.contractCallbackDataPublisher {
             await sendCommand(command: .agreement, identity: identity, payload: .agreementPayload(contract))
             contractState = try await contractCallbackDataPublisher.getOneWithTimeout(5)
         }
         return contractState
         */
    }
    
    public func retrieveProxyRepresentation(for identity: Identity) async throws {
        try await ready()
        let commandID = auditor.getNewCommandId()
        let (session, timeout, result) = try withCallbackStateLock { () throws -> (BridgeChannelSession, Int, SynchronizedFuture<Bool>) in
            guard let session = channelSessionValue else { throw BridgeChannelAuthentication.Failure.closed }
            try session.check()
            guard canStoreCallback(bytes: 0) else { throw BridgeError.transportUnavailable }
            let result = SynchronizedFuture<Bool> { promise in
                self.descriptionReplies[commandID] = RPCReply(session: session, promise: promise)
            }
            return (session, rpcReplyTimeoutSeconds, result)
        }
        defer {
            withCallbackStateLock {
                if descriptionReplies.removeValue(forKey: commandID) != nil { retireDescriptionCID(commandID) }
                auditor.removeBridgeCommand(for: commandID)
                identityProofAuthorization.complete(commandID)
            }
        }
        try await sendCommandChecked(command: .description, identity: identity, payload: nil,
                                     commandId: commandID, expectedSession: session)
        _ = try await result.getOneWithTimeout(timeout)
    }

    public func get(keypath: String, requester: Identity) async throws -> ValueType {
        let commandID = auditor.getNewCommandId()
        // The publisher retains an immediate response, even before this caller reaches
        // its await. cid ownership also makes old timeout cleanup harmless.
        var registered = false
        let result = SynchronizedFuture<ValueType> { promise in
            self.withCallbackStateLock {
                guard self.canStoreCallback(bytes: 0) else { return }
                self.valuePromises[commandID] = promise
                registered = true
            }
        }
        guard registered else { throw BridgeError.transportUnavailable }
        defer {
            _ = takeValuePromise(for: commandID)
            auditor.removeBridgeCommand(for: commandID)
            identityProofAuthorization.complete(commandID)
        }
        try await sendCommandChecked(command: .get, identity: requester, payload: .string(keypath), commandId: commandID)
        let value = try await result.getOneWithTimeout()
        if let retry = BridgeSigningBackpressure.rejection(value) { throw retry }
        return value
    }

    public func set(keypath: String, value: ValueType, requester: Identity) async throws -> ValueType? {
        try await ready()
        let commandID = auditor.getNewCommandId()
        let (session, timeout, result) = try withCallbackStateLock { () throws -> (BridgeChannelSession, Int, SynchronizedFuture<SetValueResponse>) in
            guard let session = channelSessionValue else { throw BridgeChannelAuthentication.Failure.closed }
            try session.check()
            guard canStoreCallback(bytes: 0) else { throw BridgeError.transportUnavailable }
            let result = SynchronizedFuture<SetValueResponse> { promise in
                self.setReplies[commandID] = RPCReply(session: session, promise: promise)
            }
            return (session, rpcReplyTimeoutSeconds, result)
        }
        defer {
            withCallbackStateLock {
                setReplies.removeValue(forKey: commandID)
                auditor.removeBridgeCommand(for: commandID)
                identityProofAuthorization.complete(commandID)
            }
        }
        try await sendCommandChecked(command: .set, identity: requester,
                                     payload: .keyValue(KeyValue(key: keypath, value: value)),
                                     commandId: commandID, expectedSession: session)
        let response = try await result.getOneWithTimeout(timeout)
        guard response.state == .ok else {
            if let seconds = response.retryAfterSeconds, seconds > 0 {
                throw BridgeSigningBackpressure(retryAfterSeconds: seconds)
            }
            throw SetValueError.error
        }
        return response.value
    }

    public func keys(requester: Identity) async throws -> [String] {
        _ = requester
        throw BridgeOperationError.unsupportedOperation("keys")
    }
    
    public func typeForKey(key: String, requester: Identity) async throws -> ValueType {
        _ = requester
        throw BridgeOperationError.unsupportedOperation("typeForKey:\(key)")
    }
    
    public func isMember(identity: Identity, requester: Identity) -> Bool {
        _ = identity
        _ = requester
        // Transport cannot manufacture protocol membership locally.
        return false
    }
    
    public func detach(label: String, requester: Identity) {
        retirementWork.submit { [self] in
            await sendCommand(command: .removeConnecion, identity: requester, payload: .string(label))
        }
        
    }
    
    public func dropFlow(label: String, requester: Identity) {
        retirementWork.submit { [self] in
            await sendCommand(command: .dropFlow, identity: requester, payload: .string(label))
        }
    }
    
    public func dropAllFlows(requester: Identity) {
        retirementWork.submit { [self] in
            await sendCommand(command: .unsubscribeAll, identity: requester, payload: nil)
        }
    }
    
    public func detachAll(requester: Identity) {
        retirementWork.submit { [self] in
            await sendCommand(command: .disconnectAll, identity: requester, payload: nil)
        }
    }
    
    enum BridgeError: Error {
        case noTransportForScheme
        case transportUnavailable
        case resolverIsMissing
        case noDescription
        case noOwner
        case denied
        case emitterUnavailable
        case timeout
        case someError
    }

    func resolvedEmitCell(for requester: Identity?) async throws -> Emit {
        guard !isRetired else { throw BridgeError.transportUnavailable }
        guard let currentSession = channelSession else { throw BridgeChannelAuthentication.Failure.closed }
        try currentSession.check(identity: requester, requiresIdentity: true)
        if let publisherUuid {
            guard let resolver = CellBase.defaultCellResolver else {
                throw BridgeError.resolverIsMissing
            }

            let resolvingIdentity = try inboundPublisherResolvingIdentity(for: requester)
            do {
                return try await resolvedInboundPublisher(publisherUuid, resolver: resolver, as: resolvingIdentity,
                    requester: requester, session: currentSession)
            } catch CellSetupError.ownerAuthorityUnavailable {
                // The host's lookup identity neither owns this concrete Cell nor
                // holds a Contract in it. The authenticated peer may: ask the
                // resolver again on the peer's own behalf. Its rule is unchanged
                // (proven owner, or subject of an active signed Contract), and it
                // demands the peer's key proof. Names stay with the host's lookup,
                // because resolving a name can select or create a Cell.
                guard let requester, inboundPublisherLookupIdentity != nil,
                      !requester.referencesSameSigningIdentity(as: resolvingIdentity),
                      UUID(uuidString: publisherUuid) != nil else {
                    throw CellSetupError.ownerAuthorityUnavailable
                }
                // Not kept: a revoked Contract must stop the next command, also
                // one that only asks for the Cell's description.
                return try await resolvedInboundPublisher(publisherUuid, resolver: resolver, as: requester,
                    requester: requester, session: currentSession, keepsResult: false)
            }
        }

        if let emitCellAtEndpoint {
            return emitCellAtEndpoint
        }

        throw BridgeError.emitterUnavailable
    }

    private func resolvedInboundPublisher(_ publisherUuid: String, resolver: CellResolverProtocol,
                                          as resolvingIdentity: Identity, requester: Identity?,
                                          session currentSession: BridgeChannelSession,
                                          keepsResult: Bool = true) async throws -> Emit {
        let cacheKey = [channelSession?.generation ?? "host", resolvingIdentity.uuid, resolvingIdentity.signingPublicKeyFingerprint ?? ""].joined(separator: ":")
        if let cached = try withCallbackStateLock({ () throws -> Emit? in
            inboundCacheAccessObserver?()
            guard !retired else { throw BridgeError.transportUnavailable }
            return keepsResult ? inboundEmitCellCache[cacheKey] : nil
        }) {
            return cached
        }

        let resolved = try await resolver.cellAtEndpoint(
            endpoint: "cell:///\(publisherUuid)",
            requester: resolvingIdentity
        )
        await inboundResolutionObserver?()
        return try withCallbackStateLock { () throws -> Emit in
            inboundCacheAccessObserver?()
            // A late resolution must not repopulate a retired or replaced generation.
            guard !retired else { throw BridgeError.transportUnavailable }
            guard currentSession === channelSessionValue else { throw BridgeChannelAuthentication.Failure.staleGeneration }
            try currentSession.check(identity: requester, requiresIdentity: true)
            guard keepsResult else { return resolved }
            if let cached = inboundEmitCellCache[cacheKey] { return cached }
            let cost = cacheKey.utf8.count
            if inboundEmitCellCache.count < inboundCacheMaximumCount,
               cost <= inboundCacheMaximumBytes - inboundCacheBytes {
                inboundEmitCellCache[cacheKey] = resolved
                inboundCacheBytes += cost
            }
            return resolved
        }
    }

    private func inboundPublisherResolvingIdentity(for requester: Identity?) throws -> Identity {
        if let inboundPublisherLookupIdentity {
            return inboundPublisherLookupIdentity
        }
        if let requester {
            return requester
        }
        if let owner {
            return owner
        }
        throw BridgeError.noOwner
    }

        public func sendSetValueState(for requestedKey: String, setValueState: SetValueState) {
            let publisher = takeSetValueStatePublisher(for: requestedKey)
            publisher?.send(setValueState)
            publisher?.send(completion: .finished)
        }
    
    // Internal decoding seam; callers must never log the description or decoder error.
    func configure(from description: Data) {
        do {
            let anyCell = try JSONDecoder().decode(AnyCell.self, from: description)
            self.configure(from: anyCell)
            
        } catch  {
            bridgeLog("Bridge description rejected code=invalid_description bytes=\(description.count)")
        }
        
        
    }
    
    
    
    private func configure(from description: AnyCell) {
        withDescriptionStateLock {
            identityProofAuthorization.discovered(domain: description.identityDomain, resource: description.uuid,
                                                  owner: description.owner)
            descriptionState = DescriptionState(
                uuid: description.uuid,
                agreementTemplate: description.agreementTemplate,
                identityDomain: description.identityDomain,
                name: description.name,
                feedProperties: description.feedProperties,
                describedOwner: description.owner?.publicIdentitySnapshot(),
                described: true
            )
        }
        // Subscriber callbacks and async proof traffic must never run with the
        // description lock held. No transport-wide serialization is introduced.
        self.sendSetValueState(for: ReservedKeypath.bridgesetup.rawValue, setValueState: .ok)
        
    }
    

    
  
    func addSetValueCancellableForKey(key: String, cancellable: AnyCancellable) {
        setValueForKeyCancellables[key] = cancellable
    }
    
    func removeSetValueCancellableForKey(_ key: String) {
        setValueForKeyCancellables[key]?.cancel()
        setValueForKeyCancellables[key] = nil
    }
    
//    public func connectCellPublisher(cellPublisher: Emit, label: String, requester: Identity) -> AnyPublisher<ConnectState, Error> {
//        
//        let payload: Object = ["label": .string(label), "publisher": .description(cellPublisher.announce(for: requester))]
//        Task {
//            await self.sendCommand(command: .connectEmitter, identity: requester, payload: .object(payload))
//        }
//        return PassthroughSubject<ConnectState, Error>().eraseToAnyPublisher()  // Not implemented
//    }
    
    public func attach(emitter: Emit, label: String, requester: Identity) async throws -> ConnectState {
        let advertisedEmitter = try await emitter.advertise(for: requester)
        let payload: Object = ["label": .string(label), "publisher": .description(advertisedEmitter)]
        let commandID = auditor.getNewCommandId()
        let callbackPublisher = PassthroughSubject<ConnectState, Error>()
        // G1: subscribe before the send. A response delivered inside sendData
        // (inline or loopback transport) must not hit a subscriber-less subject.
        let (result, subscription) = retainedFirstResult(callbackPublisher)
        defer { subscription.cancel() }
        guard storeConnectPublisher(callbackPublisher, for: commandID) else { throw BridgeError.transportUnavailable }

        do {
            try await sendCommandChecked(
                command: .connectEmitter,
                identity: requester,
                payload: .object(payload),
                commandId: commandID
            )
            let connectState = try await result.getOneWithTimeout()
            clearConnectPublisher(for: commandID)
            return connectState
        } catch {
            clearConnectPublisher(for: commandID)
            throw error
        }
    }

    
    /// Subscribes to `source` now and replays its first value (or failure) to
    /// the later awaiting caller. Used where a reply may arrive inside the send.
    private func retainedFirstResult<T>(_ source: PassthroughSubject<T, Error>) -> (SynchronizedFuture<T>, AnyCancellable) {
        let box = RetainedFirstResult<T>()
        let subscription = source.first().sink(receiveCompletion: { completion in
            if case .failure(let error) = completion { box.resolve(.failure(error)) }
            else { box.resolve(.failure(BridgeError.transportUnavailable)) }
        }, receiveValue: { box.resolve(.success($0)) })
        return (SynchronizedFuture<T> { promise in box.attach(promise) }, subscription)
    }

    public func absorbFlow(label: String, requester: Identity) {
        bridgeLog("Absorb flow requested")
        retirementWork.submit { [self] in
            await self.sendCommand(command: .absorbFlow, identity: requester, payload: .string(label))
        }
    }
    
    public func signMessageForIdentity(messageData: Data, identity: Identity) -> AnyPublisher<Data, Error> {
        Deferred { [weak self] () -> SynchronizedFuture<Data> in
            SynchronizedFuture { promise in
                do {
                    try IdentitySigningChallenge.validateSigningData(messageData, for: identity)
                } catch {
                    if let self {
                        self.retirementWork.submit {
                            await self.recordSigningDeniedEvent(
                                String(describing: error),
                                identity: identity,
                                reasonCode: CellSecurityReasonCode.invalidSigningChallenge
                            )
                        }
                    }
                    promise(.failure(error))
                    return
                }

                guard let self else {
                    promise(.failure(BridgeError.someError))
                    return
                }
                guard self.ready else {
                    self.retirementWork.submit {
                        await self.recordSigningDeniedEvent(
                            "bridge session is not ready",
                            identity: identity,
                            reasonCode: CellSecurityReasonCode.bridgeNotReady,
                            kind: .transportRejected,
                            requiredAction: "wait_for_bridge_ready"
                        )
                    }
                    promise(.failure(BridgeError.denied))
                    return
                }

                let task = self.retirementWork.submit(bytes: messageData.count) {
                    if let denial = await self.signingContainmentDenial(for: identity, direction: .outgoing) {
                        await self.recordSigningDeniedEvent(
                            denial.message,
                            identity: identity,
                            reasonCode: denial.reasonCode,
                            kind: .transportRejected,
                            requiredAction: denial.requiredAction
                        )
                        if let seconds = denial.retryAfterSeconds {
                            promise(.failure(BridgeSigningBackpressure(retryAfterSeconds: seconds)))
                        } else { promise(.failure(BridgeError.denied)) }
                        return
                    }

                    let commandID = self.auditor.getNewCommandId()
                    let bridgeCommand = BridgeCommand(
                        cmd: Command.sign.rawValue,
                        identity: identity.publicIdentitySnapshot(),
                        payload: .signData(messageData),
                        cid: commandID
                    )
                    guard self.storeSignRequest(
                        promise,
                        identity: identity,
                        messageData: messageData,
                        for: commandID
                    ) else { return }
                    guard self.auditor.storeBridgeCommand(bridgeCommand, for: commandID) else {
                        self.takeSignRequest(for: commandID)?.promise(.failure(BridgeChannelAuthentication.Failure.capacity))
                        return
                    }

                    guard let bridgeCommandJSON = try? JSONEncoder().encode(bridgeCommand),
                          let transport = self.transport else {
                        self.takeSignRequest(for: commandID)?.promise(.failure(BridgeError.someError))
                        self.auditor.removeBridgeCommand(for: commandID)
                        return
                    }

                    do {
                        try await transport.sendData(bridgeCommandJSON)
                    } catch {
                        self.takeSignRequest(for: commandID)?.promise(.failure(error))
                        self.auditor.removeBridgeCommand(for: commandID)
                    }
                }
                if task == nil { promise(.failure(BridgeError.transportUnavailable)) }
            }
        }.eraseToAnyPublisher()
    }

    private func sendResponse(command: Command, identity: Identity, payload: ValueType?, cid: Int, using transport: BridgeTransportProtocol?) async {
        let bridgeCommand = BridgeCommand(cmd: command.rawValue, identity: identity.publicIdentitySnapshot(), payload: payload, cid: cid)
        
        if let cloudBridgeCommandJson = try? JSONEncoder().encode(bridgeCommand),
        let transport = transport {
            do {
                try await transport.sendData(cloudBridgeCommandJson)
            } catch {
                bridgeLog("Sending response failed with error: code=operation_failed")
            }
        }
    }

    private func sendSigningDenied(
        _ message: String,
        cid: Int,
        using transport: BridgeTransportProtocol?,
        identity: Identity? = nil,
        reasonCode: String = CellSecurityReasonCode.bridgeSigningDenied,
        kind: CellSecurityEventKind = .vaultSignRejected,
        requiredAction: String = "retry_with_valid_identity_signing_challenge"
    ) async {
        bridgeLog("Rejected bridge signing request code=signing_denied cid=\(cid)")
        await recordSigningDeniedEvent(
            message,
            identity: identity,
            reasonCode: reasonCode,
            kind: kind,
            requiredAction: requiredAction
        )
        let response = BridgeCommand(cmd: "response", payload: .string("signing denied: \(message)"), cid: cid)
        if let responseJSONData = try? JSONEncoder().encode(response),
           let transport {
            try? await transport.sendData(responseJSONData)
        }
    }

    private func recordSigningDeniedEvent(
        _ message: String,
        identity: Identity?,
        reasonCode: String,
        kind: CellSecurityEventKind = .vaultSignRejected,
        requiredAction: String = "retry_with_valid_identity_signing_challenge"
    ) async {
        await CellBase.recordSecurityEvent(
            .bridgeSigningDenied(
                bridgeUUID: uuid,
                identity: identity,
                reasonCode: reasonCode,
                message: message,
                kind: kind,
                requiredAction: requiredAction,
                identityDomain: identityDomain
            )
        )
    }

    private enum SigningDirection { case incoming, outgoing }

    private func signingContainmentDenial(
        for identity: Identity, direction: SigningDirection
    ) async -> (message: String, reasonCode: String, requiredAction: String, retryAfterSeconds: Int?)? {
        guard let controller = CellBase.securityContainmentController else {
            return nil
        }

        if await controller.isQuarantined(resourceKind: "bridge", identifier: uuid) {
            return (
                "bridge is temporarily quarantined",
                CellSecurityReasonCode.bridgeQuarantined,
                "wait_for_quarantine_or_reauthenticate", nil
            )
        }

        let fingerprint = identity.signingPublicKeyFingerprint ?? "missing-signing-key"
        // Outgoing proof requests share their budget across native channel renewal.
        // Incoming requests have not passed local operation/permit authorization;
        // charging a shared scope here lets rejected attempts starve other bridges.
        let scopeResource: String
        if direction == .outgoing, let endpoint = channelSession?.endpoint {
            scopeResource = ["native", endpoint.audience, publisherUuid ?? "consumer"].joined(separator: ":")
        } else { scopeResource = uuid }
        let scope = [
            "bridge",
            scopeResource,
            "sign",
            identity.uuid,
            fingerprint,
            identityDomain
        ].joined(separator: ":")
        let decision = await controller.checkSigningRateLimit(
            scope: scope,
            policy: CellBase.securityContainmentPolicy
        )
        switch decision {
        case .allowed:
            return nil
        case .denied(let retryAfter):
            let seconds = max(1, Int(ceil(retryAfter)))
            return (
                "signing is rate limited; retry after \(seconds)s",
                CellSecurityReasonCode.signingRateLimited,
                "wait_before_retrying_signing", seconds
            )
        }
    }

    @discardableResult
    private func sendCommandChecked(
        command: Command,
        identity: Identity,
        payload: ValueType?,
        commandId: Int? = nil,
        expectedSession: BridgeChannelSession? = nil
    ) async throws -> Int {
        bridgeLog("Send command: \(command.rawValue)")
        try await ready()
        let admission = try connectionStateLock.withLock { () throws -> (BridgeChannelSession, BridgeTransportProtocol, Int, Data) in
            guard !retired else { throw BridgeError.transportUnavailable }
            guard let currentSession = channelSessionValue, let transport = transportValue else {
                throw BridgeChannelAuthentication.Failure.closed
            }
            guard expectedSession == nil || expectedSession === currentSession else { throw BridgeChannelAuthentication.Failure.staleGeneration }
            try currentSession.checkOutbound(identity: identity, requiresIdentity: true)
            let cid = commandId ?? auditor.getNewCommandId()
            let bridgeCommand = BridgeCommand(cmd: command.rawValue, identity: identity, payload: payload, cid: cid)
            guard auditor.storeBridgeCommand(bridgeCommand, for: cid) else { throw BridgeChannelAuthentication.Failure.capacity }
            var wireCommand = bridgeCommand
            wireCommand.identity = identity.publicIdentitySnapshot()
            let bytes = try JSONEncoder().encode(wireCommand)
            identityProofAuthorization.begin(bridgeCommand, now: signingWallClock(), monotonic: signingMonotonic())
            return (currentSession, transport, cid, bytes)
        }
        do { try await admission.1.sendData(admission.3) }
        catch {
            identityProofAuthorization.complete(admission.2)
            auditor.removeBridgeCommand(for: admission.2)
            await channelDidClose(admission.0)
            throw error
        }
        return admission.2
    }
    
    public func sendCommand(command: Command, identity: Identity, payload: ValueType?) async {
        do {
            try await sendCommandChecked(command: command, identity: identity, payload: payload)
        } catch {
            bridgeLog("Sending command failed with error: code=operation_failed")
        }
    }
    
    private func validateOriginSigning(_ data: Data, identity: Identity, session: BridgeChannelSession,
                                       deadline: TimeInterval, permit: BridgeIdentityProofAuthorization.Permit? = nil) throws {
        try Task.checkCancellation()
        guard signingMonotonic() < deadline, ready, session === channelSession else {
            throw BridgeChannelAuthentication.Failure.staleGeneration
        }
        let now = signingWallClock()
        _ = try IdentitySigningChallenge.validateSigningData(data, for: identity, now: now)
        if let permit, !identityProofAuthorization.isCurrent(permit, now: now, monotonic: signingMonotonic()) {
            throw BridgeChannelAuthentication.Failure.closed
        }
        try session.checkOutbound(identity: identity, requiresIdentity: true)
    }

    /// Consumes an owner-signed Contract or revocation exactly as a local call
    /// on the resolved cell would. Every outcome is answered, so a peer never
    /// waits for a timeout; a refusal carries no reason beyond the result.
    private func processExternallySignedCommand(_ command: BridgeCommand, using transport: BridgeTransportProtocol?) async {
        let isContract = command.command == .contract
        var reply: ValueType = isContract ? .contractState(.rejected) : .bool(false)
        if let identity = command.identity, case let .string(json) = command.payload {
            let bytes = Data(json.utf8)
            do {
                let publisher = try await resolvedEmitCell(for: identity)
                if isContract {
                    let contract = try JSONDecoder().decode(Contract.self, from: bytes)
                    reply = .contractState(try await publisher.acceptExternallySignedAgreement(contract, for: identity))
                } else {
                    let revocation = try JSONDecoder().decode(ContractRevocation.self, from: bytes)
                    reply = .bool(try await publisher.acceptExternallySignedRevocation(revocation, requester: identity))
                }
            } catch {
                bridgeLog("Consume command \(command.command.rawValue) rejected code=operation_failed \(command.diagnosticMetadata)")
            }
        } else {
            bridgeLog("Bridge payload rejected code=expected_signed_data \(command.diagnosticMetadata)")
        }
        let response = BridgeCommand(cmd: Command.response.rawValue, payload: reply, cid: command.cid)
        guard let bytes = try? JSONEncoder().encode(response), let transport else { return }
        do { try await transport.sendData(bytes) }
        catch { bridgeLog("Sending response failed with error: code=operation_failed") }
    }

    //Consume command is processing commands relayed over the websocket
    public func consumeCommand(command: BridgeCommand) async throws {
        var command = command
        guard !isRetired else { throw BridgeError.transportUnavailable }
        let transport = self.transport // A suspended old operation must never send on a replacement.
        guard let channelSession else { throw BridgeChannelAuthentication.Failure.unavailable }
        do {
            guard command.command != .ready else { throw BridgeChannelAuthentication.Failure.unexpectedMessage }
            try channelSession.checkInbound(command)
            if command.command != .sign, let presented = command.identity {
                command.identity = try channelSession.requester(for: presented, bridge: self)
            }
        }
        try channelSession.acquire(.operation)
        defer { channelSession.release(.operation) }
        if command.command != .sign, let presented = command.identity {
            // A transport may hydrate an identity for routing, but a public wire
            // descriptor never grants access to this process's signing vault.
            // Origin proofs for remote requesters must travel back to the peer.
            let requester = presented.publicIdentitySnapshot()
            // Preserve the intrinsic public-metadata grant installed by Identity's
            // constructor/decoder. Do not import caller-supplied runtime grants.
            requester.grants = [Grant(keypath: "displayName", permission: "r---")]
            requester.identityVault = BridgeIdentityVault(cloudBridge: self)
            command.identity = requester
        }
        bridgeLog("Consume command \(command.diagnosticMetadata)")
            switch command.command {
            case .ready:
                throw BridgeChannelAuthentication.Failure.unexpectedMessage
                
            case .admit:
                if let identity = command.identity {
                    let publisher = try await resolvedEmitCell(for: identity)
                    let connectState = await publisher.admit(context: ConnectContext(source: self, target: publisher, identity: identity))
                    if connectState != .notConnected {
                        let payload = ValueType.connectState(connectState)
                        let response = BridgeCommand(cmd: "response", payload: payload, cid: command.cid)
                        if let connectStateJSONData = try? JSONEncoder().encode(response),
                           let transport = transport {
                            do {
                                try await transport.sendData(connectStateJSONData)
                            } catch {
                                bridgeLog("Sending response failed with error: code=operation_failed")
                            }
                        } else {
                            bridgeLog("Could not encode ConnectState: \(connectState)")
                        }
                    } else {
                        bridgeLog("Connect state was not connected")
                    }
                } else {
                    bridgeLog("Connect skipped due to no decoded Identity")
                }
                //                }
            case .agreement:
                if let identity = command.identity {
                    let publisher = try await resolvedEmitCell(for: identity)
//                    Task {
                        var agreement: Agreement
                        let sentPayload = command.payload
                        
                        switch sentPayload {
                        case let .agreementPayload(value):
                            agreement =  value
                        default:
                            bridgeLog("Bridge payload rejected code=expected_agreement \(command.diagnosticMetadata)")
                            return
                        }
                        let contractState = try await publisher.addAgreement(agreement, for: identity)
                        if contractState != .template {
                            let payload = ValueType.contractState(contractState)
                            let response = BridgeCommand(cmd: "response", payload: payload, cid: command.cid)
//                            Task {
                                do {
                                    if let responseJSONData = try? JSONEncoder().encode(response),
                                       let transport = transport {
                                        try await transport.sendData(responseJSONData)
                                    }
                                } catch {
                                    bridgeLog("Consume command \(command.command.rawValue) failed with error: code=operation_failed")
                                }
//                            }
                        }
//                    }
                } else {
                    bridgeLog("No publisher in add contract")
                }
            case .contract, .revocation:
                await processExternallySignedCommand(command, using: transport)

            case .emitter:
                bridgeLog("BridgeBase consume command emitter")
                
            case .feed:
                try await processFeedCommand(command: command)
            case .description:
                await processDescriptionCommand(command: command)

                
            case .set:
                    if let identity =  command.identity,
                       case let .keyValue(payload) = command.payload,
                       let keypathLookupPublisher = try await resolvedEmitCell(for: identity) as? Meddle,
                       let setValue = payload.value
                    {
                        var setValueResponse = SetValueResponse(state: .ok)
                        do {
                            if let result = try await keypathLookupPublisher.set(keypath: payload.key, value: setValue, requester: identity) {
                                setValueResponse.value = result
                            }
                            
                            
                        } catch {
                            setValueResponse.state = .error
                            // Only the exact top-level receiver's audited gate
                            // can attest that this operation has had no effect.
                            if let rejection = error as? BridgePreEffectSigningRejection,
                               rejection.matches(keypathLookupPublisher, keypath: payload.key) {
                                setValueResponse.retryAfterSeconds = rejection.retry.retryAfterSeconds
                            }
                        }
                        
                        let response = BridgeCommand(cmd: "response", payload: .setValueResponse(setValueResponse), cid: command.cid)
                        
                            do {
                                if let responseJSONData = try? JSONEncoder().encode(response),
                                   let transport = transport {
                                    try await transport.sendData(responseJSONData)
                                }
                            } catch {
                                bridgeLog("Consume command \(command.command.rawValue) failed with error: code=operation_failed")
                            }
                        
                        
                    } else {
                        // Analyse and handle error...
                        bridgeLog("Set value for keypath failed")
                    }
                    
                
            case .get:
                guard let identity = command.identity,
                      case let .string(key) = command.payload else {
                    await sendGetErrorResponse(
                        message: "Value for keypath failed: missing identity or keypath payload",
                        cid: command.cid, using: transport
                    )
                    break
                }

                var getPublisher: (any Meddle)?
                do {
                    guard let keypathLookupPublisher = try await resolvedEmitCell(for: identity) as? Meddle else {
                        await sendGetErrorResponse(
                            message: "Value for keypath failed: publisher does not expose Meddle",
                            cid: command.cid, using: transport
                        )
                        break
                    }
                    getPublisher = keypathLookupPublisher
                    let valueType = try await keypathLookupPublisher.get(keypath: key, requester: identity)
                    let response = BridgeCommand(cmd: "response", payload: valueType, cid: command.cid)
                    if let responseJSONData = try? JSONEncoder().encode(response),
                       let transport = transport {
                        try await transport.sendData(responseJSONData)
                    }
                } catch {
                    if let rejection = error as? BridgePreEffectSigningRejection,
                       let getPublisher, rejection.matches(getPublisher, keypath: key) {
                        let response = BridgeCommand(cmd: "response", payload: rejection.retry.rejection, cid: command.cid)
                        if let bytes = try? JSONEncoder().encode(response), let transport {
                            try await transport.sendData(bytes)
                        }
                        break
                    }
                    await sendGetErrorResponse(
                        message: "Consume command \(command.cmd) failed for get(\(key)): \(error)",
                        cid: command.cid, using: transport
                    )
                }
            
            case .sign:
                bridgeLog("Got sign command")
                if let sentPayload = command.payload,
                   case let .signData(value) = sentPayload,
                   let identity = command.identity
                {
                    let challenge: IdentitySigningChallenge
                    do {
                        challenge = try IdentitySigningChallenge.validateSigningData(value, for: identity, now: signingWallClock())
                    } catch {
                        await sendSigningDenied(
                            String(describing: error),
                            cid: command.cid,
                            using: transport,
                            identity: identity,
                            reasonCode: CellSecurityReasonCode.invalidSigningChallenge
                        )
                        return
                    }
                    // Freeze the remaining challenge window before any lookup.
                    // A backward wall-clock jump cannot prolong a held request.
                    let signingDeadline = signingMonotonic() + max(0, min(IdentitySigningChallenge.defaultValidity,
                        challenge.expiresAt - signingWallClock().timeIntervalSince1970))
                    guard ready else {
                        await sendSigningDenied(
                            "bridge session is not ready",
                            cid: command.cid,
                            using: transport,
                            identity: identity,
                            reasonCode: CellSecurityReasonCode.bridgeNotReady,
                            kind: .transportRejected,
                            requiredAction: "wait_for_bridge_ready"
                        )
                        return
                    }
                    if let denial = await signingContainmentDenial(for: identity, direction: .incoming) {
                        await sendSigningDenied(
                            denial.message,
                            cid: command.cid,
                            using: transport,
                            identity: identity,
                            reasonCode: denial.reasonCode,
                            kind: .transportRejected,
                            requiredAction: denial.requiredAction
                        )
                        return
                    }
                    try validateOriginSigning(value, identity: identity, session: channelSession, deadline: signingDeadline)
                    guard let permit = identityProofAuthorization.permit(for: challenge, identity: identity, now: signingWallClock(), monotonic: signingMonotonic()),
                          await permit.vault.identityExistInVault(permit.identity) else {
                        await sendSigningDenied(
                            "no active local operation authorizes this identity and challenge scope",
                            cid: command.cid,
                            using: transport,
                            identity: identity,
                            reasonCode: "unexpected_identity_signing_challenge"
                        )
                        return
                    }
                    try validateOriginSigning(value, identity: identity, session: channelSession, deadline: signingDeadline, permit: permit)
                    do {
                        let replayDecision = await consumeSigningChallenge(challenge, signingWallClock())
                        guard replayDecision == .accepted else {
                            await sendSigningDenied(
                                "signing challenge rejected: \(replayDecision)",
                                cid: command.cid,
                                using: transport,
                                identity: identity,
                                reasonCode: replayDecision.reasonCode,
                                kind: replayDecision == .replay ? .signingChallengeReplay : .vaultSignRejected,
                                requiredAction: replayDecision.requiredAction
                            )
                            return
                        }
                    }
                    
                    try validateOriginSigning(value, identity: identity, session: channelSession, deadline: signingDeadline, permit: permit)
                        do {
                            let signatureData = try await permit.vault.signMessageForIdentity(messageData: value, identity: permit.identity)
                            try validateOriginSigning(value, identity: identity, session: channelSession, deadline: signingDeadline, permit: permit)
                            await self.sendResponse(command: .response, identity: identity, payload: .signature(signatureData), cid: command.cid, using: transport)
                        } catch {
                            bridgeLog("Consume command signing data failed with error: code=operation_failed")
                            await self.sendSigningDenied(
                                String(describing: error),
                                cid: command.cid,
                                using: transport,
                                identity: identity,
                                reasonCode: CellSecurityReasonCode.bridgeSigningDenied
                            )
                        }
                    
                }
                
            case .disconnectAll:
                if
                    let identity =  command.identity,
                    let client = try await resolvedEmitCell(for: identity) as? Absorb
                {
                    client.detachAll(requester: identity)
                }
                
            case .unsubscribeAll:
                if
                    let identity =  command.identity,
                    let client = try await resolvedEmitCell(for: identity) as? Absorb
                {
                    client.dropAllFlows(requester: identity)
                }

            case .stopFeed:
                try await processStopFeedCommand(command: command)
                
            case .removeConnecion:
                if
                    let identity =  command.identity,
                    let client = try await resolvedEmitCell(for: identity) as? Absorb,
                    case let .string(label) = command.payload
                {
                    client.detach(label: label, requester: identity)
                }
                
            case .dropFlow:
                if
                    let identity =  command.identity,
                    let client = try await resolvedEmitCell(for: identity) as? Absorb,
                    case let .string(label) = command.payload
                {
                    client.dropFlow(label: label, requester: identity)
                }
                
            case .attachedStatus:
                bridgeLog("AttachedStatus command")
                if
                    let identity =  command.identity,
                    let client = try await resolvedEmitCell(for: identity) as? Absorb,
                    case let .string(label) = command.payload
                {
                    _ = try await client.attachedStatus(for: label, requester: identity)
                }
                
            case .attachedStatuses:
                bridgeLog("AttachedStatuses command")
                if
                    let identity =  command.identity,
                    let client = try await resolvedEmitCell(for: identity) as? Absorb
                {
                    _ = try await client.attachedStatuses(requester: identity)
                }
                
            case .response: // Will have to rewrite this later
                try await self.consumeResponse(command: command)
            default:
                bridgeLog("Could not recognise command: \(command.command.rawValue)")
            }
    }

    private func sendGetErrorResponse(message: String, cid: Int, using transport: BridgeTransportProtocol?) async {
        bridgeLog("Bridge get rejected code=get_failed cid=\(cid)")
        let response = BridgeCommand(cmd: "response", payload: .string("failure: \(message)"), cid: cid)
        do {
            if let responseJSONData = try? JSONEncoder().encode(response),
               let transport {
                try await transport.sendData(responseJSONData)
            }
        } catch {
            bridgeLog("Sending get error response failed with error: code=operation_failed")
        }
    }
  
    private func processDescriptionCommand(command: BridgeCommand) async {
        let transport = self.transport
        let identity = command.identity
        guard let identity = identity else {
            return
        }
        let publisher: Emit
        do {
            publisher = try await resolvedEmitCell(for: identity)
        } catch {
            bridgeLog("Failed to resolve emit cell at endpoint: code=operation_failed")
            return
        }
        do {
            let advertisedPublisher = try await publisher.advertise(for: identity)
            let payload = ValueType.description(advertisedPublisher)
            let response = BridgeCommand(cmd: "response", payload: payload, cid: command.cid)
            
            if let responseJSONData = try? JSONEncoder().encode(response),
               let transport = transport {
                try await transport.sendData(responseJSONData)
            }
        } catch {
            bridgeLog("Consume command \(command.command.rawValue) failed with error: code=operation_failed")
        }
    }

    // All mutable delivery state shares the Base lifecycle lock. Exactly one
    // worker drains a feed; publisher completion is a terminal marker, not teardown.
    private final class FeedDelivery {
        let commandID: Int
        let session: BridgeChannelSession
        let transport: BridgeTransportProtocol
        let lease: BridgeChannelResourceLease
        var queue: [Data] = []
        var running = false
        var completion: Subscribers.Completion<Error>?
        var retired = false
        init(commandID: Int, session: BridgeChannelSession, transport: BridgeTransportProtocol,
             lease: BridgeChannelResourceLease) {
            self.commandID = commandID; self.session = session
            self.transport = transport; self.lease = lease
        }
    }
    private var feedDelivery: FeedDelivery?

    private func processFeedCommand(command: BridgeCommand) async throws {
        guard let currentSession = channelSession else { throw BridgeChannelAuthentication.Failure.closed }
        if let identity =  command.identity {
            let reserved = withCallbackStateLock { () -> Bool in
                guard !feedAdmissionPending else { return false }
                feedAdmissionPending = true
                return true
            }
            guard reserved else { throw BridgeChannelAuthentication.Failure.capacity }
            defer { withCallbackStateLock { if currentSession === channelSessionValue { feedAdmissionPending = false } } }
            let emitter = try await resolvedEmitCell(for: identity)
            if withCallbackStateLock({ feedDelivery == nil }) {
                let lease = try BridgeChannelResourceLease(session: currentSession, resource: .feed)
                let publisher: AnyPublisher<FlowElement, Error>
                do {
                    publisher = try await emitter.flow(requester: identity)
                    try withCallbackStateLock {
                        guard !retired else { throw BridgeError.transportUnavailable }
                        guard currentSession === channelSessionValue else { throw BridgeChannelAuthentication.Failure.staleGeneration }
                        try currentSession.check(identity: identity, requiresIdentity: true)
                        inboundFeedCommandID = command.cid
                        inboundFeedRequester = identity
                        guard let transport = transportValue else { throw BridgeError.transportUnavailable }
                        feedActive = true
                        setupFlow(commandCid: command.cid, from: publisher, lease: lease,
                                  generation: currentSession, transport: transport)
                    }
                } catch { lease.release(); throw error }
            }
        }
    }

    private func processStopFeedCommand(command: BridgeCommand) async throws {
        withCallbackStateLock {
            guard let identity = command.identity,
                  case let .integer(feedCommandID) = command.payload,
                  feedCommandID == inboundFeedCommandID,
                  let inboundFeedRequester,
                  bridgeIdentitiesReferenceSame(inboundFeedRequester, identity) else {
                bridgeLog("Rejected stopFeed command that did not match the active feed")
                return
            }
            retireFeedDelivery()
        }
    }

    private func bridgeIdentitiesReferenceSame(_ trusted: Identity, _ presented: Identity) -> Bool {
        guard trusted.uuid == presented.uuid,
              let trustedFingerprint = trusted.signingPublicKeyFingerprint,
              let presentedFingerprint = presented.signingPublicKeyFingerprint else {
            return false
        }
        return trustedFingerprint == presentedFingerprint
    }
    
    private func setupFlow(commandCid: Int, from publisher: AnyPublisher<FlowElement, Error>,
                           lease: BridgeChannelResourceLease, generation: BridgeChannelSession,
                           transport: BridgeTransportProtocol) {
        let delivery = FeedDelivery(commandID: commandCid, session: generation, transport: transport, lease: lease)
        feedDelivery = delivery
        let subscription = publisher.sink(receiveCompletion: { [weak self] completion in
            self?.withCallbackStateLock {
                guard self?.feedDelivery === delivery, !delivery.retired else { return }
                switch completion {
                case .finished:
                    delivery.completion = completion
                    self?.startFeedDrain(delivery)
                case .failure:
                    // Upstream failure can revoke authorization. Explicitly fail
                    // queued values now; never drain them after that revocation.
                    self?.failFeedDelivery(delivery)
                }
            }
        }, receiveValue: { [weak self] element in
            self?.withCallbackStateLock {
                guard let self, self.feedDelivery === delivery, !delivery.retired,
                      delivery.completion == nil else { return }
                do {
                    guard self.queuedFeedDeliveries < 32 else { throw BridgeChannelAuthentication.Failure.capacity }
                    try generation.check()
                    let data = try JSONEncoder().encode(BridgeCommand(cmd: "response", payload: .flowElement(element), cid: commandCid))
                    // G2: never send a frame the peer's inbound limit (1 MiB) refuses.
                    guard data.count <= 1024 * 1024 else { throw BridgeChannelAuthentication.Failure.capacity }
                    try generation.acquire(.operation)
                    do { try generation.acquireSend(bytes: data.count) }
                    catch { generation.release(.operation); throw error }
                    // Queued and in-flight values retain both existing operation
                    // and byte budgets. The transport also accounts for its wire copy.
                    self.queuedFeedDeliveries += 1
                    delivery.queue.append(data)
                    self.startFeedDrain(delivery)
                } catch BridgeChannelAuthentication.Failure.capacity {
                    // G2: a feed quota refusal (count, bytes or frame size) is
                    // terminal for the bridge instead of leaving it half-open.
                    // Retirement owns the single physical close and joins the
                    // held drain; no second close is started here.
                    bridgeLog("Feed delivery refused cid=\(delivery.commandID) code=capacity")
                    if self.feedDelivery === delivery { self.retireFeedDelivery() }
                    self.beginRetirement()
                } catch {
                    self.failFeedDelivery(delivery)
                }
            }
        })
        // A finite publisher can complete synchronously inside sink.
        if feedDelivery === delivery, !delivery.retired { feedCancellable = subscription }
        else { subscription.cancel() }
    }

    private func startFeedDrain(_ delivery: FeedDelivery) {
        guard !delivery.running else { return }
        // Empty completion retains the existing synchronous retirement contract.
        // Queued/in-flight values still require ordered drain before this point.
        if delivery.queue.isEmpty, let completion = delivery.completion {
            switch completion {
            case .finished: retireFeedDelivery()
            case .failure: failFeedDelivery(delivery)
            }
            return
        }
        delivery.running = true
        // Owned by the retirement lifetime; a refused drain is a terminal feed failure.
        if retirementWork.submit({ [self] in await drainFeed(delivery) }) == nil {
            delivery.running = false
            failFeedDelivery(delivery)
        }
    }

    private func releaseFeedValue(_ data: Data, from delivery: FeedDelivery) {
        delivery.session.releaseSend(bytes: data.count)
        delivery.session.release(.operation)
        queuedFeedDeliveries -= 1
    }

    // Called with the lifecycle lock held. An admitted send owns its reservations
    // until it returns, even if stop/close/reconnect discards the remaining queue.
    private func retireFeedDelivery() {
        guard let delivery = feedDelivery else { return }
        feedDelivery = nil
        delivery.retired = true
        for data in delivery.queue { releaseFeedValue(data, from: delivery) }
        delivery.queue.removeAll()
        if !delivery.running { delivery.lease.release() }
        let subscription = feedCancellable
        feedCancellable = nil
        inboundFeedCommandID = nil
        inboundFeedRequester = nil
        feedActive = false
        subscription?.cancel()
    }

    private func failFeedDelivery(_ delivery: FeedDelivery) {
        guard !delivery.retired else { return }
        bridgeLog("Feed delivery failed cid=\(delivery.commandID) code=operation_failed")
        if feedDelivery === delivery { retireFeedDelivery() }
        // Close the captured transport: a mux logical close does not revoke its
        // siblings, and an old failure cannot close a replacement transport.
        if retirementWork.submit({ await delivery.transport.close() }) == nil {
            Task { await delivery.transport.close() }
        }
    }

    private func drainFeed(_ delivery: FeedDelivery) async {
        while true {
            let data = withCallbackStateLock { () -> Data? in
                guard !delivery.retired else {
                    delivery.running = false
                    delivery.lease.release()
                    return nil
                }
                guard delivery.session === channelSessionValue,
                      feedDelivery === delivery, (try? delivery.session.check()) != nil else {
                    failFeedDelivery(delivery)
                    delivery.running = false
                    delivery.lease.release()
                    return nil
                }
                if !delivery.queue.isEmpty { return delivery.queue.removeFirst() }
                delivery.running = false
                if let completion = delivery.completion {
                    switch completion {
                    case .finished: retireFeedDelivery()
                    case .failure: failFeedDelivery(delivery)
                    }
                }
                return nil
            }
            guard let data else { return }
            do {
                try await delivery.transport.sendData(data)
                withCallbackStateLock { releaseFeedValue(data, from: delivery) }
            } catch {
                withCallbackStateLock {
                    releaseFeedValue(data, from: delivery)
                    failFeedDelivery(delivery)
                }
            }
        }
    }

    // This is the processing of responses of commands sent over the websocket
    /// Scheduling hint for an ordered physical adapter, never authorization.
    /// Use the locally registered request, including failure responses, rather
    /// than trusting a remote signature-shaped payload to bypass flow ordering.
    public func isOriginSigningResponse(_ command: BridgeCommand) -> Bool {
        connectionStateLock.withLock {
            command.command == .response && auditor.loadBridgeCommandForCommandId(command.cid)?.command == .sign
        }
    }

    public func consumeResponse(command: BridgeCommand) async throws {
        guard !isRetired else { throw BridgeError.transportUnavailable }
        guard let channelSession else { throw BridgeChannelAuthentication.Failure.unavailable }
        try channelSession.checkInbound(command)
        bridgeLog("Consume response \(command.diagnosticMetadata)")

        guard let lookedUp = auditor.loadBridgeCommandForCommandId(command.cid) else {
            bridgeLog("Unmatched response code=unknown_cid \(command.diagnosticMetadata)")
            return
        }
        await afterResponseLookup?(lookedUp)
        try connectionStateLock.withLock {
            guard !retired else { throw BridgeError.transportUnavailable }
            guard channelSession === channelSessionValue else { throw BridgeChannelAuthentication.Failure.staleGeneration }
            try channelSession.checkInbound(command)
            // Re-read the registered operation under the lifecycle lock. A copy
            // returned before retirement/timeout conveys no publication rights.
            guard let commandRequest = auditor.loadBridgeCommandForCommandId(command.cid) else { return }
            let retainCommandForStream = commandRequest.command == .feed
            if !retainCommandForStream { auditor.removeBridgeCommand(for: command.cid) }
            if !retainCommandForStream { identityProofAuthorization.complete(command.cid) }
            switch commandRequest.command {
            case .description:
                // G5: a description request that ended without its reply
                // (timed out or replaced) leaves a tombstone; a late response
                // for that cid never configures the bridge, even if the cid is
                // audited again. Other audited cids keep main's behavior.
                guard !retiredDescriptionCIDs.contains(command.cid) else {
                    bridgeLog("Unmatched response code=stale_description \(command.diagnosticMetadata)")
                    return
                }
                let reply = descriptionReplies.removeValue(forKey: command.cid)
                guard reply == nil || reply?.session === channelSession else { return }
                if case let .description(value) = command.payload {
                    self.configure(from: value)
                    reply?.promise(.success(true))
                } else {
                    bridgeLog("Bridge payload rejected code=expected_description \(command.diagnosticMetadata)")
                    reply?.promise(.failure(ValueTypeError.unexpectedValueType))
                }

            case .admit, .connectEmitter:
                let promise = takeConnectPromise(for: command.cid)
                let publisher = takeConnectPublisher(for: command.cid)
                if let sentPayload = command.payload {
                    
                    switch sentPayload {
                    case let .connectState(value):
                        promise?(.success(value))
                        publisher?.send(value)
                        publisher?.send(completion: .finished)
                    default:
                        bridgeLog("Bridge payload rejected code=expected_connect \(command.diagnosticMetadata)")
                        promise?(.failure(ValueTypeError.unexpectedValueType))
                        publisher?.send(completion: .failure(ValueTypeError.unexpectedValueType))
                    }
                } else {
                    bridgeLog("Missing payload")
                    promise?(.failure(ValueTypeError.unexpectedValueType))
                    publisher?.send(completion: .failure(ValueTypeError.unexpectedValueType))
                }
                
            case .agreement:
                let promise = takeContractPromise(for: command.cid)
                let publisher = takeContractPublisher(for: command.cid)
                if let sentPayload = command.payload {
                    switch sentPayload {
                    case let .contractState(value):
                        promise?(.success(value))
                        publisher?.send(value)
                        publisher?.send(completion: .finished)
                    default:
                        bridgeLog("Bridge payload rejected code=expected_contract \(command.diagnosticMetadata)")
                        promise?(.failure(ValueTypeError.unexpectedValueType))
                        publisher?.send(completion: .failure(ValueTypeError.unexpectedValueType))
                    }
                } else {
                    promise?(.failure(ValueTypeError.unexpectedValueType))
                    publisher?.send(completion: .failure(ValueTypeError.unexpectedValueType))
                }
                
            case .feed:
                if let sentPayload = command.payload {
                    
                    switch sentPayload {
                    case let .flowElement(value):
                        flowElementCallbackDataPublisher.send(value)
                        
                    default:
                        bridgeLog("Bridge payload rejected code=expected_flow \(command.diagnosticMetadata)")
                    }
                }
                
            case .emitter:
                bridgeLog("BridgeBase consume response emitter")
                
                
            case .set:
                guard let reply = setReplies.removeValue(forKey: command.cid),
                      reply.session === channelSession else { return }
                if case let .setValueResponse(value) = command.payload {
                    reply.promise(.success(value))
                } else {
                    reply.promise(.failure(ValueTypeError.unexpectedValueType))
                }

            case .get, .contract, .revocation:
                if let sentPayload = command.payload {
                    takeValuePromise(for: command.cid)?(.success(sentPayload))
                }
                
            case .sign:
                bridgeLog("Got sign response")
                let signRequest = takeSignRequest(for: command.cid)
                switch command.payload {
                case let .signature(value):
                    guard let signRequest else {
                        bridgeLog("No pending sign request for response cid=\(command.cid)")
                        break
                    }
                    let verified = IdentityPublicKeySignatureVerifier.verify(
                        signature: value,
                        messageData: signRequest.messageData,
                        identity: signRequest.identity
                    )
                    guard verified else {
                        bridgeLog("Bridge sign response failed verification for cid=\(command.cid)")
                        signRequest.promise(.failure(IdentityVaultError.signingFailed))
                        break
                    }
                    signRequest.promise(.success(value))
                    
                    
                default:
                    bridgeLog("Did not get signature as payload")
                    signRequest?.promise(.failure(ValueTypeError.unexpectedValueType))
                }
            
             
            case .attachedStatus:
                bridgeLog("Got attachedStatus response")
                switch command.payload {
                case let .signature(value):
                    signCallbackDataPublisher?.send(value)
                    signCallbackDataPublisher?.send(completion: .finished)
                    
                    
                default:
                    bridgeLog("Did not get signature as payload")
                    signCallbackDataPublisher?.send(completion: .failure(ValueTypeError.unexpectedValueType))
                }
               signCallbackCancellable = nil
                
            case .attachedStatuses:
                bridgeLog("Got attachedStatuses response")
                switch command.payload {
                case let .signature(value):
                    signCallbackDataPublisher?.send(value)
                    signCallbackDataPublisher?.send(completion: .finished)
                    
                    
                default:
                    bridgeLog("Did not get signature as payload")
                    signCallbackDataPublisher?.send(completion: .failure(ValueTypeError.unexpectedValueType))
                }
               signCallbackCancellable = nil
                
            default:
                bridgeLog("Response did not match request \(commandRequest.diagnosticMetadata)")
            }

        }
    }
   
    private func extractCommand(_ incomingData: Data) async throws {
//        Task {
            if let command = try? JSONDecoder().decode(BridgeCommand.self, from: incomingData)
               
            {
                if let transport = transport,
                    let identity = command.identity { // is there commands without identity?
                    let vault = await transport.identityVault(for: identity)
                    
                    switch command.command {
                    case .response:
                        command.identity?.identityVault = vault
                        try await consumeResponse(command: command)
                        
                    default:
                        command.identity?.identityVault = vault
                        try await self.consumeCommand(command: command)
                    }
                }
            }
//        }
    }
    
    /// A late callback from a retired socket cannot invalidate its replacement.
    func channelDidClose(_ session: BridgeChannelSession) async {
        connectionStateLock.withLock {
            guard channelSessionValue === session else { return }
            session.close()
            failPendingChannelWork()
        }
    }

    /// Ends one logical channel without revoking sibling channels on its socket.
    func retireLogicalChannel() async {
        connectionStateLock.withLock {
            failPendingChannelWork()
            channelSessionValue = nil
            transportValue = nil
        }
    }

    private func failPendingChannelWork() {
        connectionStateLock.withLock {
            ready = false
            identityProofAuthorization.reset()
            feedCancellable?.cancel(); feedCancellable = nil
            withCallbackStateLock { retireFeedDelivery() }
            flowElementCallbackCancellable?.cancel(); flowElementCallbackCancellable = nil
            outboundFeedStartTask?.cancel()
            let requests = withCallbackStateLock { () -> [SignRequest] in
                let requests = Array(signCallbackRequests.values)
                signCallbackRequests.removeAll()
                return requests
            }
            for request in requests { request.cleanupTask?.cancel(); request.promise(.failure(BridgeChannelAuthentication.Failure.closed)) }
            let failPending: [() -> Void] = withCallbackStateLock {
                let failure = BridgeChannelAuthentication.Failure.closed
                var callbacks: [() -> Void] = []
                for promise in connectCallbackPromises.values { callbacks.append { promise(.failure(failure)) } }
                for promise in contractCallbackPromises.values { callbacks.append { promise(.failure(failure)) } }
                for subject in connectCallbackDataPublishers.values { callbacks.append { subject.send(completion: .failure(failure)) } }
                for subject in contractCallbackDataPublishers.values { callbacks.append { subject.send(completion: .failure(failure)) } }
                for promise in valuePromises.values { callbacks.append { promise(.failure(failure)) } }
                for subject in setValueForKeyCallbackDataPublishers.values { callbacks.append { subject.send(completion: .failure(failure)) } }
                for reply in setReplies.values { callbacks.append { reply.promise(.failure(failure)) } }
                for reply in descriptionReplies.values { callbacks.append { reply.promise(.failure(failure)) } }
                connectCallbackPromises.removeAll(); contractCallbackPromises.removeAll()
                connectCallbackDataPublishers.removeAll(); contractCallbackDataPublishers.removeAll()
                valuePromises.removeAll(); setValueForKeyCallbackDataPublishers.removeAll()
                setReplies.removeAll(); descriptionReplies.removeAll()
                inboundFeedCommandID = nil; inboundFeedRequester = nil; feedActive = false
                return callbacks
            }
            failPending.forEach { $0() }
            // Wakes current waiters, then leaves a failed signal for later ones,
            // also when the lost channel had already become ready.
            readiness.resolve(.failure(BridgeChannelAuthentication.Failure.closed))
            readiness = Self.pendingReadiness()
            readiness.resolve(.failure(BridgeChannelAuthentication.Failure.closed))
            feedAwaitingFirstSubscriber = false; pendingFeedElements.removeAll(); pendingFeedOverflow = false
            feedPublisher2.send(completion: .failure(BridgeChannelAuthentication.Failure.closed))
            auditor.clear()
        }
    }

    public func pushError(errorMessage: String?, error: Error?) async {
        let legacyUUID: String? = connectionStateLock.withLock {
            let legacy = channelSessionValue == nil
            channelSessionValue?.close()
            failPendingChannelWork()
            if let errorMessage {
                flowElementCallbackDataPublisher.send(FlowElement(title: "Bridge error", content: .string(errorMessage),
                    properties: FlowElement.Properties(type: .alert, contentType: .string)))
            }
            if let error {
                let event: Object = ["type": .string("closing"), "origin": .string(uuid)]
                flowElementCallbackDataPublisher.send(FlowElement(title: "closing", content: .object(event),
                    properties: FlowElement.Properties(type: .event, contentType: .object)))
                flowElementCallbackDataPublisher.send(completion: .failure(error))
            }
            return legacy && error != nil ? uuid : nil
        }
        if let legacyUUID, let resolver = CellBase.defaultCellResolver { await resolver.unregisterEmitCell(uuid: legacyUUID) }
    }

    public func attachedStatus(for label: String, requester: Identity) async throws -> ConnectionStatus {
        bridgeLog("Bridge base attachedStatus")
        return ConnectionStatus(name: "Not implemented", connected: true, active: true)
    }
    
    public func attachedStatuses(requester: Identity) async throws -> [ConnectionStatus] {
        bridgeLog("Bridge base attachedStatuses")
        return [ConnectionStatus]()
    }
    
}

/// Holds back a completion until downstream has its subscription.
///
/// OpenCombine 0.14, used on Linux, registers a subscriber with a
/// `PassthroughSubject` before it calls `receive(subscription:)`, so another
/// thread can complete the subscriber in between. Operators such as `first()`
/// drop a completion that comes before their subscription, and the subscriber
/// then never hears that the channel was lost.
struct BridgeSubscriptionFirstPublisher: Publisher {
    typealias Output = FlowElement
    typealias Failure = Error
    let source: PassthroughSubject<FlowElement, Error>

    func receive<S: Subscriber>(subscriber: S) where S.Input == FlowElement, S.Failure == Error {
        source.receive(subscriber: Inner(downstream: AnySubscriber(subscriber)))
    }

    private final class Inner: Subscriber, @unchecked Sendable {
        typealias Input = FlowElement
        typealias Failure = Error
        private let lock = NSLock()
        private let downstream: AnySubscriber<FlowElement, Error>
        // Both guarded by `lock`, which is never held while calling out.
        private var subscribed = false
        private var held: Subscribers.Completion<Error>?

        init(downstream: AnySubscriber<FlowElement, Error>) {
            self.downstream = downstream
        }

        func receive(subscription: Subscription) {
            downstream.receive(subscription: subscription)
            let completion = lock.withLock { () -> Subscribers.Completion<Error>? in
                subscribed = true
                defer { held = nil }
                return held
            }
            if let completion { downstream.receive(completion: completion) }
        }

        func receive(_ input: FlowElement) -> Subscribers.Demand {
            downstream.receive(input)
        }

        func receive(completion: Subscribers.Completion<Error>) {
            let deliver = lock.withLock { () -> Bool in
                if !subscribed { held = completion }
                return subscribed
            }
            if deliver { downstream.receive(completion: completion) }
        }
    }
}

// Loopback helper (D239), kept on main as a building block: it starts work only
// after receive(subscriber:) returned, closing the initial-frame gap without
// buffering. Main's BridgeBase.flow() keeps its eager start contract.
struct BridgeFeedSubscriptionPublisher: Publisher {
    typealias Output = FlowElement
    typealias Failure = Error
    let source: AnyPublisher<FlowElement, Error>
    let start: () -> Void
    func receive<S: Subscriber>(subscriber: S) where S.Input == FlowElement, S.Failure == Error {
        source.receive(subscriber: subscriber)
        start()
    }
}

/// One-shot result that may resolve before or after its promise is attached.
final class RetainedFirstResult<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var promise: ((Result<T, Error>) -> Void)?
    func resolve(_ value: Result<T, Error>) {
        let deliver = lock.withLock { () -> ((Result<T, Error>) -> Void)? in
            guard result == nil else { return nil }
            result = value
            let p = promise; promise = nil; return p
        }
        deliver?(value)
    }
    func attach(_ promise: @escaping (Result<T, Error>) -> Void) {
        let ready = lock.withLock { () -> Result<T, Error>? in
            if let result { return result }
            self.promise = promise; return nil
        }
        if let ready { promise(ready) }
    }
}
