// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@testable import CellBase

/// Heap payload, so that a torn or unpublished read is a memory fault.
private final class Payload: Error, @unchecked Sendable {
    let text: String
    init(_ number: Int) { text = String(repeating: "x", count: 40) + String(number) }
}

private final class Recorder<Output>: Subscriber, @unchecked Sendable {
    typealias Input = Output
    typealias Failure = Error

    private let lock = NSLock()
    private var held: Subscription?
    private var log: [String] = []
    private let initialDemand: Subscribers.Demand

    init(demand: Subscribers.Demand) { initialDemand = demand }

    var events: [String] { lock.withLock { log } }
    var subscription: Subscription? { lock.withLock { held } }

    func receive(subscription: Subscription) {
        lock.withLock { held = subscription }
        if initialDemand > .none { subscription.request(initialDemand) }
    }
    func receive(_ input: Output) -> Subscribers.Demand {
        lock.withLock { log.append("value \(input)") }
        return .none
    }
    func receive(completion: Subscribers.Completion<Error>) {
        lock.withLock {
            if case .failure = completion { log.append("failure") } else { log.append("finished") }
        }
    }
}

final class SynchronizedFutureTests: XCTestCase {
    private func make<T>(_ type: T.Type) -> (SynchronizedFuture<T>, SynchronizedFuture<T>.Promise) {
        var promise: SynchronizedFuture<T>.Promise!
        let future = SynchronizedFuture<T> { promise = $0 }
        return (future, promise)
    }

    func testFirstResultIsRetainedAndValueWaitsForDemand() {
        let (future, promise) = make(Int.self)
        promise(.success(1))
        promise(.success(2))
        let recorder = Recorder<Int>(demand: .none)
        future.subscribe(recorder)
        XCTAssertEqual(recorder.events, [])
        recorder.subscription?.request(.max(1))
        recorder.subscription?.request(.max(1))
        XCTAssertEqual(recorder.events, ["value 1", "finished"])
    }

    func testResultAfterSubscriptionIsDeliveredOnce() {
        let (future, promise) = make(Int.self)
        let eager = Recorder<Int>(demand: .unlimited), idle = Recorder<Int>(demand: .none)
        future.subscribe(eager)
        future.subscribe(idle)
        promise(.success(7))
        promise(.failure(Payload(0)))
        XCTAssertEqual(eager.events, ["value 7", "finished"])
        XCTAssertEqual(idle.events, [])
        idle.subscription?.request(.unlimited)
        XCTAssertEqual(idle.events, ["value 7", "finished"])
    }

    func testFailureNeedsNoDemand() {
        let (early, earlyPromise) = make(Int.self)
        let waiting = Recorder<Int>(demand: .none)
        early.subscribe(waiting)
        earlyPromise(.failure(Payload(0)))
        XCTAssertEqual(waiting.events, ["failure"])

        let late = Recorder<Int>(demand: .none)
        early.subscribe(late)
        XCTAssertEqual(late.events, ["failure"])
    }

    func testCancelStopsDeliveryAndReleasesSubscriber() {
        let (future, promise) = make(Int.self)
        weak var released: Recorder<Int>?
        var subscription: Subscription?
        do {
            let recorder = Recorder<Int>(demand: .unlimited)
            released = recorder
            future.subscribe(recorder)
            subscription = recorder.subscription
            subscription?.cancel()
            promise(.success(1))
            XCTAssertEqual(recorder.events, [])
        }
        XCTAssertNil(released)
        subscription?.request(.unlimited)
    }

    /// With OpenCombine's `Future` in place of `SynchronizedFuture` this crashes
    /// on Linux within a few hundred thousand rounds.
    func testResolutionRacingSubscriptionDeliversIntactResultOnce() {
        let resolving = DispatchQueue(label: "resolve"), subscribing = DispatchQueue(label: "subscribe")
        let lock = NSLock()
        var intact = 0
        let rounds = 100_000
        for round in 0..<rounds {
            let (future, promise) = make(Payload.self)
            let delivered = DispatchSemaphore(value: 0), group = DispatchGroup()
            var cancellable: AnyCancellable?
            let accept: (Payload) -> Void = { payload in
                if payload.text.hasSuffix(String(round)) { lock.withLock { intact += 1 } }
                delivered.signal()
            }
            resolving.async(group: group) {
                promise(round.isMultiple(of: 2) ? .success(Payload(round)) : .failure(Payload(round)))
            }
            subscribing.async(group: group) {
                cancellable = future.first().sink(
                    receiveCompletion: { if case .failure(let error) = $0 { accept(error as! Payload) } },
                    receiveValue: accept
                )
            }
            guard delivered.wait(timeout: .now() + 5) == .success else { return XCTFail("Lost result in round \(round)") }
            group.wait()
            XCTAssertEqual(delivered.wait(timeout: .now()), .timedOut, "Delivered twice in round \(round)")
            cancellable?.cancel()
        }
        XCTAssertEqual(lock.withLock { intact }, rounds)
    }

    /// Every awaiting RPC path of the bridge, with the reply arriving on another
    /// task while the caller subscribes. The round count keeps the suite quick;
    /// raise it to about 20 000 to provoke the old crash on Linux.
    func testBridgeRepliesRacingTheAwaitingCaller() async throws {
        let owner = await MockIdentityVault().identity(for: "ordering", makeNewIfNotFound: true)!
        let wire = BridgeLifecycleWire(), bridge = BridgeBase(owner: owner)
        wire.channelSession = try await authenticatedSessionFixture(principal: owner)
        let replies = NSLock()
        var pending: [Task<Void, Error>] = []
        wire.beforeAccept = { command in
            let payload: ValueType
            switch command.command {
            case .get: payload = .string("got")
            case .set: payload = .setValueResponse(.init(state: .ok, value: .string("set")))
            case .admit, .connectEmitter: payload = .connectState(.connected)
            case .agreement: payload = .contractState(.signed)
            case .description:
                payload = .description(AnyCell(uuid: "raced", name: "raced",
                    contractTemplate: Agreement(owner: owner), identityDomain: "ordering"))
            default: return
            }
            let reply = Task.detached { try await bridge.consumeResponse(command: orderingReply(to: command, payload: payload)) }
            replies.withLock { pending.append(reply) }
        }
        try await bridge.setTransport(wire, connection: .outbound)
        try bridge.activateAuthenticatedChannel()
        let emitter = await BridgeOrderingFeedCell(owner: owner)
        let agreement = Agreement(owner: owner)

        for _ in 0..<200 {
            let got = try await bridge.get(keypath: "key", requester: owner)
            XCTAssertEqual(got, .string("got"))
            let set = try await bridge.set(keypath: "key", value: .integer(1), requester: owner)
            XCTAssertEqual(set, .string("set"))
            let admitted = await bridge.admit(context: ConnectContext(source: nil, target: bridge, identity: owner))
            XCTAssertEqual(admitted, .connected)
            let attached = try await bridge.attach(emitter: emitter, label: "raced", requester: owner)
            XCTAssertEqual(attached, .connected)
            let agreed = try await bridge.addAgreement(agreement, for: owner)
            XCTAssertEqual(agreed, .signed)
            try await bridge.retrieveProxyRepresentation(for: owner)
        }
        XCTAssertEqual(bridge.uuid, "raced")
        for reply in replies.withLock({ pending }) { try await reply.value }
        await bridge.channelDidClose(try XCTUnwrap(wire.channelSession))
    }
}
