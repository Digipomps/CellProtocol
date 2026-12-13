// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

/// A single-result publisher that may be resolved from any thread while it is
/// being subscribed. Use it instead of `Future` wherever that can happen:
/// OpenCombine 0.14, used on Linux, reads the result in
/// `Future.Conduit.request` without the lock that guards the write, which
/// corrupts memory and kills the process with signal 11.
///
/// It behaves like `Future`: the first result wins and is retained for later
/// subscribers, a value waits for demand, a failure does not.
///
/// `lock` guards the result and the state of every subscription, and is never
/// held while calling out.
final class SynchronizedFuture<Output>: Publisher, @unchecked Sendable {
    typealias Failure = Error
    typealias Promise = (Result<Output, Error>) -> Void

    private let lock = NSLock()
    private var result: Result<Output, Error>?
    /// Subscriptions that exist before the result does.
    private var waiting: [Conduit] = []

    init(_ attemptToFulfill: (@escaping Promise) -> Void) {
        attemptToFulfill { self.resolve($0) }
    }

    func receive<S: Subscriber>(subscriber: S) where S.Input == Output, S.Failure == Error {
        let conduit = Conduit(parent: self, downstream: AnySubscriber(subscriber))
        subscriber.receive(subscription: conduit)
        // Only now may another thread deliver: downstream has its subscription.
        let ready = lock.withLock { () -> Delivery? in
            guard conduit.downstream != nil else { return nil }
            guard result != nil else {
                waiting.append(conduit)
                return nil
            }
            return lockedClaim(conduit)
        }
        deliver(ready)
    }

    private typealias Delivery = (downstream: AnySubscriber<Output, Error>, result: Result<Output, Error>)

    private func resolve(_ value: Result<Output, Error>) {
        let ready = lock.withLock { () -> [Delivery] in
            guard result == nil else { return [] }
            result = value
            let conduits = waiting
            waiting = []
            return conduits.compactMap { lockedClaim($0) }
        }
        ready.forEach { deliver($0) }
    }

    /// Takes the downstream if its result can be delivered now, so that it is
    /// delivered exactly once.
    private func lockedClaim(_ conduit: Conduit) -> Delivery? {
        guard let result, let downstream = conduit.downstream else { return nil }
        if case .success = result, !conduit.requested { return nil }
        conduit.downstream = nil
        return (downstream, result)
    }

    private func deliver(_ delivery: Delivery?) {
        guard let delivery else { return }
        switch delivery.result {
        case .success(let output):
            _ = delivery.downstream.receive(output)
            delivery.downstream.receive(completion: .finished)
        case .failure(let error):
            delivery.downstream.receive(completion: .failure(error))
        }
    }

    private final class Conduit: Subscription {
        private let parent: SynchronizedFuture
        // Both guarded by `parent.lock`.
        var downstream: AnySubscriber<Output, Error>?
        var requested = false

        init(parent: SynchronizedFuture, downstream: AnySubscriber<Output, Error>) {
            self.parent = parent
            self.downstream = downstream
        }

        func request(_ demand: Subscribers.Demand) {
            let ready = parent.lock.withLock { () -> Delivery? in
                guard demand > .none else { return nil }
                requested = true
                return parent.lockedClaim(self)
            }
            parent.deliver(ready)
        }

        func cancel() {
            // Released after the lock: its deinit may call back in here.
            let released = parent.lock.withLock { () -> AnySubscriber<Output, Error>? in
                parent.waiting.removeAll { $0 === self }
                defer { downstream = nil }
                return downstream
            }
            withExtendedLifetime(released) {}
        }
    }
}
