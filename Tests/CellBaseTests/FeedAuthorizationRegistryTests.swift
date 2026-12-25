// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@testable import CellBase

final class FeedAuthorizationRegistryTests: XCTestCase {
    private actor Gate {
        private var pending: CheckedContinuation<Void, Never>?
        private var arrivals: [CheckedContinuation<Void, Never>] = []
        private var arrived = false
        func wait() async {
            arrived = true
            arrivals.forEach { $0.resume() }
            arrivals.removeAll()
            await withCheckedContinuation { pending = $0 }
        }
        func waitForArrival() async {
            if arrived { return }
            await withCheckedContinuation { arrivals.append($0) }
        }
        func release() { pending?.resume(); pending = nil }
    }

    private final class Values {
        private let lock = NSLock()
        private var values: [String] = []
        func receive(_ element: FlowElement) { lock.withLock { values.append(element.title) } }
        var snapshot: [String] { lock.withLock { values } }
    }

    func testBurstKeepsOrderAndPropagatesNormalCompletion() async throws {
        let registry = FeedAuthorizationRegistry()
        let source = PassthroughSubject<FlowElement, Error>()
        let values = Values()
        let completed = expectation(description: "normal completion after authorized queue drains")
        let subscription = registry.publisher(upstream: source.eraseToAnyPublisher(), subjectUUID: "reader") {
            await Task.yield()
            return true
        }.sink(receiveCompletion: { completion in
            if case .failure(let error) = completion { XCTFail("Unexpected failure: \(error)") }
            completed.fulfill()
        }, receiveValue: { values.receive($0) })
        for index in 0..<100 { source.send(element(index)) }
        source.send(completion: .finished)
        await fulfillment(of: [completed], timeout: 3)
        XCTAssertEqual(values.snapshot, (0..<100).map(String.init))
        subscription.cancel()
    }

    func testBlockedAuthorizationFailsExplicitlyOnOverflowWithoutLeakingBufferedData() async throws {
        let registry = FeedAuthorizationRegistry()
        let source = PassthroughSubject<FlowElement, Error>()
        let gate = Gate()
        let values = Values()
        let failed = expectation(description: "bounded queue fails on overflow")
        let subscription = registry.publisher(upstream: source.eraseToAnyPublisher(), subjectUUID: "reader") {
            await gate.wait()
            return true
        }.sink(receiveCompletion: { completion in
            guard case .failure(let error) = completion,
                  case GeneralCellErrors.flowBufferOverflow = error else {
                return XCTFail("Expected explicit overflow failure")
            }
            failed.fulfill()
        }, receiveValue: { values.receive($0) })
        source.send(element(0))
        await gate.waitForArrival()
        for index in 1...257 { source.send(element(index)) }
        await fulfillment(of: [failed], timeout: 2)
        await gate.release()
        XCTAssertTrue(values.snapshot.isEmpty)
        subscription.cancel()
    }

    func testCancellationDuringAuthorizationDoesNotDeliverLateValue() async throws {
        let registry = FeedAuthorizationRegistry()
        let source = PassthroughSubject<FlowElement, Error>()
        let gate = Gate()
        let values = Values()
        let checkReturned = expectation(description: "cancelled authorization unwinds")
        let subscription = registry.publisher(upstream: source.eraseToAnyPublisher(), subjectUUID: "reader") {
            await gate.wait()
            checkReturned.fulfill()
            return true
        }.sink(receiveCompletion: { _ in XCTFail("Cancellation must not deliver a completion") }, receiveValue: { values.receive($0) })
        source.send(element(0))
        await gate.waitForArrival()
        subscription.cancel()
        await gate.release()
        await fulfillment(of: [checkReturned], timeout: 2)
        source.send(element(1))
        XCTAssertTrue(values.snapshot.isEmpty)
    }

    /// Regression: on Linux this crashed with signal 11 when the authorization
    /// check resolved on one thread while its result was being subscribed to on
    /// another. Each check below is as short as possible to keep that window hot.
    /// A crash, not an assertion, is the failure mode.
    func testRapidAuthorizationUnderLoadKeepsOrderForEverySubscriber() async throws {
        for _ in 0..<200 {
            let registry = FeedAuthorizationRegistry()
            let source = PassthroughSubject<FlowElement, Error>()
            let completed = expectation(description: "all subscribers complete")
            completed.expectedFulfillmentCount = 3
            let received = (0..<3).map { _ in Values() }
            let subscriptions = received.map { values in
                registry.publisher(upstream: source.eraseToAnyPublisher(), subjectUUID: "reader") { true }
                    .sink(receiveCompletion: { _ in completed.fulfill() }, receiveValue: { values.receive($0) })
            }
            for index in 0..<40 { source.send(element(index)) }
            source.send(completion: .finished)
            await fulfillment(of: [completed], timeout: 10)
            for values in received { XCTAssertEqual(values.snapshot, (0..<40).map(String.init)) }
            subscriptions.forEach { $0.cancel() }
        }
    }

    /// Regression: cancelling while checks were completing and more values were
    /// being sent from several threads also crashed with signal 11.
    func testCancellationRacingDeliveryFromConcurrentSendersDoesNotCrash() async {
        for _ in 0..<300 {
            let registry = FeedAuthorizationRegistry()
            let source = PassthroughSubject<FlowElement, Error>()
            let subscriptions = (0..<3).map { _ in
                registry.publisher(upstream: source.eraseToAnyPublisher(), subjectUUID: "reader") { true }
                    .sink(receiveCompletion: { _ in }, receiveValue: { _ in })
            }
            await withTaskGroup(of: Void.self) { group in
                for _ in 0..<4 {
                    group.addTask { for index in 0..<40 { source.send(self.element(index)) } }
                }
                group.addTask {
                    for subscription in subscriptions {
                        for _ in 0..<Int.random(in: 0...50) { await Task.yield() }
                        subscription.cancel()
                    }
                }
            }
        }
    }

    func testRevocationDuringStalledCheckDeniesAndReleasesTheSender() async throws {
        let registry = FeedAuthorizationRegistry()
        let source = PassthroughSubject<FlowElement, Error>()
        let gate = Gate()
        let values = Values()
        let allowed = Flag()
        let denied = expectation(description: "revoked subscription is denied")
        let released = expectation(description: "sender no longer waits for the dropped value")
        let subscription = registry.publisher(upstream: source.eraseToAnyPublisher(), subjectUUID: "reader") {
            guard allowed.value else { return false }
            await gate.wait()
            return true
        }.sink(receiveCompletion: { completion in
            guard case .failure(let error) = completion, case StreamState.denied = error else {
                return XCTFail("Expected denial")
            }
            denied.fulfill()
        }, receiveValue: { values.receive($0) })
        let delivery = FlowDeliveryFlight(valid: { true })
        FlowDeliveryFlight.$current.withValue(delivery) { source.send(element(0)) }
        delivery.finishScheduling()
        await gate.waitForArrival()
        allowed.value = false
        await registry.revalidate(subjectUUID: "reader")
        Task { await delivery.wait(); released.fulfill() }
        await fulfillment(of: [denied, released], timeout: 2)
        await gate.release()
        XCTAssertTrue(values.snapshot.isEmpty)
        subscription.cancel()
    }

    private final class Flag {
        private let lock = NSLock()
        private var stored = true
        var value: Bool {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }

    private func element(_ index: Int) -> FlowElement {
        FlowElement(title: String(index), content: .number(index), properties: nil)
    }
}
