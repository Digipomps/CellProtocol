// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

private struct AuthorizedFeedElement {
    let element: FlowElement
    let ticket: FlowDeliveryFlight.Ticket?
}

/// Each subscription owns its revocation signal and an ordered, bounded queue.
/// A publisher obtained earlier is not a durable access grant.
///
/// The queue and the authorization loop are written out here instead of being
/// composed from `buffer`, `flatMap` and `Future`. OpenCombine 0.14, used on
/// Linux, reads shared state in `Future.Conduit.request` and
/// `FlatMap.Outer.requestOneMorePublisher` without the lock that guards the
/// writes. With checks completing on other threads, that corrupted memory and
/// killed the process with signal 11.
final class FeedAuthorizationRegistry {
    private static let queueLimit = 256

    private let lock = NSLock()
    private var leases: [UUID: Lease] = [:]

    struct Subject: Hashable {
        let uuid: String
        let signingKeyFingerprint: String?
    }

    func publisher(
        upstream: AnyPublisher<FlowElement, Error>,
        subjectUUID: String,
        signingKeyFingerprint: String? = nil,
        authorize: @escaping () async -> Bool
    ) -> AnyPublisher<FlowElement, Error> {
        AuthorizedFeedPublisher(
            registry: self,
            upstream: upstream,
            subject: Subject(uuid: subjectUUID, signingKeyFingerprint: signingKeyFingerprint),
            authorize: authorize
        ).eraseToAnyPublisher()
    }

    /// Complete before removeMember returns. Public/owner access that remains
    /// valid is preserved; only subscriptions that lost authority are denied.
    func revalidate(subjectUUID: String) async {
        await revalidate { $0.uuid == subjectUUID }
    }

    // Even a successful authorization can prompt the subscriber's vault.
    func revalidate(lapsedSubjects: Set<Subject>) async {
        await revalidate { lapsedSubjects.contains($0) }
    }

    private func revalidate(matching matches: (Subject) -> Bool) async {
        let matching = lock.withLock { leases.values.filter { matches($0.subject) } }
        for lease in matching where !(await lease.subscription.authorize()) {
            lease.subscription.fail(StreamState.denied)
        }
    }

    private struct Lease {
        let subject: Subject
        let subscription: AuthorizedFeedSubscription
    }

    private func insert(_ lease: Lease, id: UUID) { lock.withLock { leases[id] = lease } }
    private func remove(_ id: UUID) { lock.withLock { _ = leases.removeValue(forKey: id) } }

    private struct AuthorizedFeedPublisher: Publisher {
        typealias Output = FlowElement
        typealias Failure = Error

        weak var registry: FeedAuthorizationRegistry?
        let upstream: AnyPublisher<FlowElement, Error>
        let subject: Subject
        let authorize: () async -> Bool

        func receive<S: Subscriber>(subscriber: S) where S.Input == FlowElement, S.Failure == Error {
            let id = UUID()
            let subscription = AuthorizedFeedSubscription(
                downstream: AnySubscriber(subscriber),
                authorize: authorize,
                onClose: { [weak registry] in registry?.remove(id) }
            )
            guard let registry else {
                subscription.start { }
                subscription.fail(StreamState.denied)
                return
            }
            subscription.start {
                registry.insert(Lease(subject: subject, subscription: subscription), id: id)
            }
            if !subscription.isClosed { upstream.subscribe(subscription) }
        }
    }

    /// One downstream subscription. `lock` guards all mutable state and is never
    /// held while calling out; `deliveryLock` serializes calls into downstream.
    private final class AuthorizedFeedSubscription: Subscriber, Subscription {
        typealias Input = FlowElement
        typealias Failure = Error

        let authorize: () async -> Bool

        private let lock = NSLock()
        private let deliveryLock = NSRecursiveLock()
        private let onClose: () -> Void
        private var downstream: AnySubscriber<FlowElement, Error>?
        private var upstream: Subscription?
        private var queue: [AuthorizedFeedElement] = []
        private var demand = Subscribers.Demand.none
        private var upstreamFinished = false
        private var closed = false
        private var worker: Task<Void, Never>?
        private var checking: FlowDeliveryFlight.Ticket?

        init(
            downstream: AnySubscriber<FlowElement, Error>,
            authorize: @escaping () async -> Bool,
            onClose: @escaping () -> Void
        ) {
            self.downstream = downstream
            self.authorize = authorize
            self.onClose = onClose
        }

        var isClosed: Bool { lock.withLock { closed } }

        /// Holding `deliveryLock` makes a concurrent revocation wait until
        /// downstream has its subscription before it sends the denial.
        func start(register: () -> Void) {
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            register()
            lock.withLock { downstream }?.receive(subscription: self)
        }

        func fail(_ error: Error) {
            guard let downstream = close() else { return }
            send(.failure(error), to: downstream)
        }

        // MARK: Subscription

        func request(_ demand: Subscribers.Demand) {
            lock.withLock {
                guard !closed else { return }
                self.demand += demand
                lockedStartWorker()
            }
        }

        func cancel() { _ = close() }

        // MARK: Upstream subscriber

        func receive(subscription: Subscription) {
            let accepted = lock.withLock { () -> Bool in
                guard !closed, upstream == nil else { return false }
                upstream = subscription
                return true
            }
            // Unlimited upstream demand: bursts hit the explicit queue bound
            // below instead of being dropped at the source.
            if accepted { subscription.request(.unlimited) } else { subscription.cancel() }
        }

        func receive(_ input: FlowElement) -> Subscribers.Demand {
            // Reserved synchronously, while the sender's flight is still current.
            let element = AuthorizedFeedElement(element: input, ticket: FlowDeliveryFlight.current?.reserve())
            let overflowed = lock.withLock { () -> Bool in
                guard !closed, !upstreamFinished else { return false }
                guard queue.count < FeedAuthorizationRegistry.queueLimit else { return true }
                queue.append(element)
                lockedStartWorker()
                return false
            }
            // Close at once so nothing more is delivered, but signal downstream
            // from another task: this call is still inside the sender's send.
            if overflowed, let downstream = close() {
                Task { self.send(.failure(GeneralCellErrors.flowBufferOverflow), to: downstream) }
            }
            return .none
        }

        func receive(completion: Subscribers.Completion<Error>) {
            switch completion {
            case .failure(let error):
                fail(error)
            case .finished:
                let drained = lock.withLock { () -> Bool in
                    guard !closed else { return false }
                    upstreamFinished = true
                    return worker == nil && queue.isEmpty
                }
                if drained { finish() }
            }
        }

        // MARK: Authorized delivery

        private func lockedStartWorker() {
            guard !closed, worker == nil, demand > .none, !queue.isEmpty else { return }
            FlowDeliveryFlight.$current.withValue(nil) {
                worker = Task { await self.drain() }
            }
        }

        private enum Step {
            case check(AuthorizedFeedElement)
            case finish
            case stop
        }

        private func nextStep() -> Step {
            lock.withLock {
                guard !closed else { return .stop }
                if queue.isEmpty && upstreamFinished {
                    worker = nil
                    return .finish
                }
                guard !queue.isEmpty, demand > .none else {
                    worker = nil
                    return .stop
                }
                demand -= 1
                let next = queue.removeFirst()
                checking = next.ticket
                return .check(next)
            }
        }

        /// At most one runs per subscription, so values stay in order and only
        /// one authorization check is outstanding.
        private func drain() async {
            while true {
                switch nextStep() {
                case .check(let next):
                    let allowed = await authorize()
                    guard !isClosed else { return }
                    guard allowed else {
                        fail(StreamState.denied)
                        return
                    }
                    deliver(next)
                case .finish:
                    finish()
                    return
                case .stop:
                    return
                }
            }
        }

        private func deliver(_ next: AuthorizedFeedElement) {
            defer { next.ticket?.finish() }
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            let target = lock.withLock { () -> AnySubscriber<FlowElement, Error>? in
                checking = nil
                return closed ? nil : downstream
            }
            guard let target else { return }
            guard next.ticket?.shouldDeliver() ?? true else {
                lock.withLock { demand += 1 }
                return
            }
            let more = target.receive(next.element)
            if more > .none { lock.withLock { demand += more } }
        }

        private func finish() {
            guard let downstream = close() else { return }
            send(.finished, to: downstream)
        }

        private func send(_ completion: Subscribers.Completion<Error>, to downstream: AnySubscriber<FlowElement, Error>) {
            deliveryLock.lock()
            defer { deliveryLock.unlock() }
            downstream.receive(completion: completion)
        }

        /// Ends the subscription exactly once, dropping queued values and
        /// releasing their senders. Returns downstream to the winning caller.
        private func close() -> AnySubscriber<FlowElement, Error>? {
            let state = lock.withLock { () -> (
                downstream: AnySubscriber<FlowElement, Error>?,
                upstream: Subscription?,
                queue: [AuthorizedFeedElement],
                worker: Task<Void, Never>?,
                checking: FlowDeliveryFlight.Ticket?
            )? in
                guard !closed else { return nil }
                closed = true
                defer {
                    downstream = nil
                    upstream = nil
                    queue = []
                    worker = nil
                    checking = nil
                }
                return (downstream, upstream, queue, worker, checking)
            }
            guard let state else { return nil }
            onClose()
            state.worker?.cancel()
            state.upstream?.cancel()
            state.checking?.finish()
            state.queue.forEach { $0.ticket?.finish() }
            return state.downstream
        }
    }
}
