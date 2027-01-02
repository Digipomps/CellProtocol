// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

#if os(macOS)
import Combine
import XCTest
@testable import CellApple
@testable import CellBase

/// Time that only moves when the test says so.
private final class SteeredClock: @unchecked Sendable {
    private struct Waiter { let id: UUID; let deadline: TimeInterval; let resume: (Bool) -> Void }
    private let lock = NSLock()
    private var time: TimeInterval = 1_000_000
    private var waiters: [Waiter] = []
    private(set) var asked: [TimeInterval] = []

    var armed: Int { lock.withLock { waiters.count } }
    var now: TimeInterval { lock.withLock { time } }
    var delays: [TimeInterval] { lock.withLock { asked } }

    var clock: RichDocumentClock {
        RichDocumentClock(now: { Date(timeIntervalSince1970: self.now) }, wait: { try await self.wait($0) })
    }

    private func wait(_ seconds: TimeInterval) async throws {
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let cancelled = lock.withLock { () -> Bool in
                    if Task.isCancelled { return true }
                    asked.append(seconds)
                    waiters.append(Waiter(id: id, deadline: time + seconds) {
                        $0 ? continuation.resume() : continuation.resume(throwing: CancellationError())
                    })
                    return false
                }
                if cancelled { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            let waiter = lock.withLock { () -> Waiter? in
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index)
            }
            waiter?.resume(false)
        }
    }

    /// Moves time to each deadline in turn, letting the work it starts settle.
    func advance(_ seconds: TimeInterval) async {
        let end = now + seconds
        while true {
            await settle()
            let due = lock.withLock { () -> Waiter? in
                guard let next = waiters.min(by: { $0.deadline < $1.deadline }), next.deadline <= end else { time = end; return nil }
                time = max(time, next.deadline)
                waiters.removeAll { $0.id == next.id }
                return next
            }
            guard let due else { break }
            due.resume(true)
        }
        await settle()
    }
}

/// Lets work already started run to its next wait. Not a clock: it only yields.
private func settle() async {
    for _ in 0..<400 { await Task.yield() }
    try? await Task.sleep(nanoseconds: 20_000_000)
    for _ in 0..<400 { await Task.yield() }
}

/// Follows the rules of CellScaffold `RichDocumentState.apply` for text and presence.
private actor CountingCell {
    var revision = 0, sequence = 0, reads = 0, attempts = 0
    var document = RichTextDelta([.insert("Hei du\n")])
    var events: [RichDocumentSnapshot.Event] = []
    var presence: [RichDocumentSnapshot.Presence] = []
    var received: [RichDocumentCommand] = []
    var offline = false, denied = false, storagePending = false
    var gate: CheckedContinuation<Void, Never>?
    var holdReads = false

    func set(offline: Bool) { self.offline = offline }
    func set(denied: Bool) { self.denied = denied }
    func set(storagePending: Bool) { self.storagePending = storagePending }
    func set(holdReads: Bool) { self.holdReads = holdReads; if !holdReads { gate?.resume(); gate = nil } }
    func set(presence: [RichDocumentSnapshot.Presence]) { self.presence = presence; sequence += 1 }
    var kinds: [String] { received.map(\.kind) }
    var presenceSent: [RichDocumentCommand] { received.filter { $0.kind == "presence" } }

    private func value() -> ValueType {
        RichTextValue(encoding: RichDocumentSnapshot(documentId: "d", revision: revision, sequence: sequence, ops: document.ops,
                                                     presence: presence, events: events))!.valueType
    }
    func current() async throws -> ValueType? {
        reads += 1
        if holdReads { await withCheckedContinuation { gate = $0 } }
        if offline { throw URLError(.notConnectedToInternet) }
        if denied { throw StreamState.denied }
        return value()
    }
    func send(_ value: ValueType) throws -> ValueType? {
        attempts += 1
        if offline { throw URLError(.notConnectedToInternet) }
        if storagePending { return .object(["status": .string("persistencePending")]) }
        let command = try JSONDecoder().decode(RichDocumentCommand.self, from: JSONEncoder().encode(RichTextValue(valueType: value)!))
        return .object(["status": .string(apply(command, author: "me")), "current": self.value()])
    }
    @discardableResult
    func apply(_ command: RichDocumentCommand, author: String) -> String {
        guard command.baseRevision == revision else { return "conflict" }
        received.append(command); sequence += 1
        if command.kind == "delta" {
            document = document.compose(RichTextDelta(command.ops ?? [])); revision += 1
            events.append(.init(sequence: sequence, revision: revision, author: author, command: command))
        }
        return "accepted"
    }
    func writeAsAnotherClient(_ text: String) {
        apply(RichDocumentCommand(clientId: UUID().uuidString, baseRevision: revision, kind: "delta", ops: [.insert(text)]), author: "other")
        received.removeLast()
    }
}

@MainActor
final class RichDocumentWithoutPollingTests: XCTestCase {
    private final class Surface: RichDocumentTextSurface {
        let richTextStorage = NSMutableAttributedString()
        var richSelection = NSRange(location: 0, length: 0)
        var isComposing = false
        func richTextDidChangeProgrammatically() {}
        func type(_ text: String, in model: RichDocumentEditorModel) {
            richTextStorage.insert(NSAttributedString(string: text, attributes: model.typingAttributes(at: 0)), at: 0)
            model.textDidChange(editLocation: 0)
        }
    }

    private struct Fixture {
        let cell = CountingCell()
        let time = SteeredClock()
        let flow = PassthroughSubject<FlowElement, Error>()
        let wake = PassthroughSubject<Void, Never>()
        let surface: Surface
        let model: RichDocumentEditorModel
        @MainActor init() {
            let cell = self.cell
            surface = Surface()
            model = RichDocumentEditorModel(session: RichDocumentSession(
                transport: RichDocumentClosureTransport(current: { try await cell.current() }, send: { try await cell.send($0) }),
                clock: time.clock))
            model.surface = surface
        }
        @MainActor func start() async {
            model.start(flow: flow.eraseToAnyPublisher(), wake: wake.eraseToAnyPublisher())
            await settle()
        }
        func announce() {
            var element = FlowElement(title: "document.delta", content: .string("x"), properties: .init(type: .event, contentType: .string))
            element.topic = "document.change"
            flow.send(element)
        }
    }

    // test.native.stille-null
    func testNothingHappensWhenNothingHappens() async {
        let f = Fixture()
        await f.start()
        var reads = await f.cell.reads
        XCTAssertEqual(reads, 1, "one read when the document opens")
        XCTAssertEqual(f.time.armed, 0, "no timer is waiting")
        await f.time.advance(3600)
        reads = await f.cell.reads
        let attempts = await f.cell.attempts
        XCTAssertEqual(reads, 1, "0 reads in an hour without events")
        XCTAssertEqual(attempts, 0, "0 sends in an hour without events")
        XCTAssertEqual(f.time.delays, [], "nothing ever asked to be woken")
    }

    // test.native.annen-klient
    func testAnotherClientsTextArrivesWithFlowAlone() async {
        let f = Fixture()
        await f.start()
        await f.cell.writeAsAnotherClient("Ny. ")
        XCTAssertEqual(f.surface.richTextStorage.string, "Hei du\n")
        f.announce()
        await settle()
        XCTAssertEqual(f.surface.richTextStorage.string, "Ny. Hei du\n")
        let reads = await f.cell.reads
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(f.time.delays, [], "time did not move and no timer was used")
    }

    func testTextWrittenDuringABreakArrivesWhenTheConnectionIsBack() async {
        let f = Fixture()
        await f.start()
        await f.cell.writeAsAnotherClient("Under bruddet. ")
        f.wake.send()
        await settle()
        XCTAssertEqual(f.surface.richTextStorage.string, "Under bruddet. Hei du\n")
    }

    func testAReadThatBringsTheConnectionUpDoesNotStartAnother() async {
        let f = Fixture()
        await f.start()
        await f.cell.set(offline: true)
        await f.cell.set(holdReads: true)
        f.wake.send()
        await settle()
        f.wake.send()
        await settle()
        await f.cell.set(holdReads: false)
        await settle()
        let reads = await f.cell.reads
        XCTAssertEqual(reads, 2, "the failed read waits for its retry")
        XCTAssertEqual(f.time.delays, [1])
    }

    func testManyFlowElementsBecomeAtMostOneMoreRead() async {
        let f = Fixture()
        await f.start()
        await f.cell.set(holdReads: true)
        for _ in 0..<20 { f.announce() }
        await settle()
        await f.cell.set(holdReads: false)
        await settle()
        let reads = await f.cell.reads
        XCTAssertEqual(reads, 3, "opening, one running and one for the rest")
    }

    // test.native.lukk-aapne
    func testFlowStillArrivesAfterCloseAndReopen() async {
        let f = Fixture()
        await f.start()
        f.model.stop()
        f.announce()
        await settle()
        var reads = await f.cell.reads
        XCTAssertEqual(reads, 1, "a closed editor does not read")
        f.model.start()
        await settle()
        await f.cell.writeAsAnotherClient("Etterpå. ")
        f.announce()
        await settle()
        XCTAssertEqual(f.surface.richTextStorage.string, "Etterpå. Hei du\n")
        reads = await f.cell.reads
        XCTAssertEqual(reads, 3)
    }

    // test.native.backoff
    func testUnreachableCellIsRetriedWithGrowingDelayAndThenLeftAlone() async {
        let f = Fixture()
        await f.cell.set(offline: true)
        await f.start()
        await f.time.advance(300)
        XCTAssertEqual(Array(f.time.delays.prefix(9)), [1, 2, 4, 8, 16, 32, 60, 60, 60])
        await f.cell.set(offline: false)
        await f.time.advance(60)
        XCTAssertEqual(f.surface.richTextStorage.string, "Hei du\n")
        XCTAssertEqual(f.time.armed, 0)
        let reads = await f.cell.reads
        await f.time.advance(3600)
        let later = await f.cell.reads
        XCTAssertEqual(later, reads, "silent once the cell answered")
    }

    func testTypingWhileUnreachableDoesNotAddAttemptsAndIsDelivered() async {
        let f = Fixture()
        await f.start()
        await f.cell.set(offline: true)
        f.surface.type("a", in: f.model)
        await settle()
        for letter in ["b", "c", "d", "e"] { f.surface.type(letter, in: f.model); await settle() }
        var attempts = await f.cell.attempts
        XCTAssertEqual(attempts, 1, "the armed retry sends the queue")
        XCTAssertEqual(f.model.status, .offline(pending: 2))
        await f.cell.set(offline: false)
        await f.time.advance(1)
        let text = await f.cell.document.plainText
        XCTAssertEqual(text, "edcbaHei du\n")
        XCTAssertEqual(f.model.status, .saved)
        XCTAssertEqual(f.time.armed, 0)
        attempts = await f.cell.attempts
        XCTAssertEqual(attempts, 3)
    }

    func testPendingStorageWaitsForAnEventNotATimer() async {
        let f = Fixture()
        await f.start()
        await f.cell.set(storagePending: true)
        f.surface.type("a", in: f.model)
        await settle()
        XCTAssertEqual(f.model.status, .waitingForSafeStorage)
        XCTAssertEqual(f.time.armed, 0)
        await f.time.advance(3600)
        let attempts = await f.cell.attempts
        XCTAssertEqual(attempts, 1)
        await f.cell.set(storagePending: false)
        f.wake.send()
        await settle()
        let text = await f.cell.document.plainText
        XCTAssertEqual(text, "aHei du\n")
        XCTAssertEqual(f.model.status, .saved)
    }

    func testRefusalIsAnAnswerAndIsNotRetried() async {
        let f = Fixture()
        await f.cell.set(denied: true)
        await f.start()
        XCTAssertEqual(f.model.status, .denied)
        XCTAssertEqual(f.time.armed, 0)
    }

    // test.native.presence-hendelser
    func testPresenceFollowsTheCursorAndLeavingOnly() async {
        let f = Fixture()
        await f.start()
        f.model.selectionChanged(NSRange(location: 1, length: 0))
        await f.time.advance(0.3)
        f.model.selectionChanged(NSRange(location: 2, length: 3))
        await f.time.advance(0.5)
        var sent = await f.cell.presenceSent
        XCTAssertEqual(sent.count, 0, "the cursor has not rested for 600 ms")
        await f.time.advance(0.2)
        sent = await f.cell.presenceSent
        XCTAssertEqual(sent.map(\.range), [.init(index: 2, length: 3)])
        await f.time.advance(3600)
        sent = await f.cell.presenceSent
        XCTAssertEqual(sent.count, 1, "a cursor at rest sends nothing")
        f.model.selectionChanged(NSRange(location: 2, length: 3))
        await f.time.advance(1)
        sent = await f.cell.presenceSent
        XCTAssertEqual(sent.count, 1, "the same place is not a move")
        f.model.stop()
        await settle()
        sent = await f.cell.presenceSent
        XCTAssertEqual(sent.count, 2)
        XCTAssertNil(sent.last?.range, "leaving clears the position")
    }

    func testClosingWithoutAPositionSendsNothing() async {
        let f = Fixture()
        await f.start()
        f.model.stop()
        await settle()
        let attempts = await f.cell.attempts
        XCTAssertEqual(attempts, 0)
    }

    func testPresenceWaitsForTextAndThenSendsTheLastPosition() async {
        let f = Fixture()
        await f.start()
        await f.cell.set(storagePending: true)
        f.surface.type("abc", in: f.model)
        f.model.selectionChanged(NSRange(location: 3, length: 0))
        await f.time.advance(1)
        var kinds = await f.cell.kinds
        XCTAssertEqual(kinds, [])
        await f.cell.set(storagePending: false)
        f.wake.send()
        await settle()
        kinds = await f.cell.kinds
        XCTAssertEqual(kinds, ["delta", "presence"])
        let sent = await f.cell.presenceSent
        XCTAssertEqual(sent.last?.range, .init(index: 3, length: 0))
    }

    func testAnotherWritersCaretExpiresWithOneTimer() async {
        let f = Fixture()
        await f.cell.set(presence: [.init(author: "other", clientId: "k", range: .init(index: 1, length: 0), updatedAt: f.time.now - 30)])
        await f.start()
        XCTAssertEqual(f.model.peerCarets.count, 1)
        await f.time.advance(59)
        XCTAssertEqual(f.model.peerCarets.count, 1)
        await f.time.advance(1)
        XCTAssertEqual(f.model.peerCarets.count, 0)
        XCTAssertEqual(f.time.armed, 0)
        let reads = await f.cell.reads
        XCTAssertEqual(reads, 1, "expiry is local")
    }

    // Host signals
    func testHostForwardsOnlyNewElements() {
        func element(_ id: String) -> FlowElement { FlowElement(id: id, title: id, content: .string(id), properties: nil) }
        let list = CurrentValueSubject<[FlowElement], Never>([element("old")])
        var seen: [String] = []
        let subscription = RichDocumentHostSignals.newest(in: list.eraseToAnyPublisher())
            .sink(receiveCompletion: { _ in }, receiveValue: { seen.append($0.id) })
        list.send([element("new"), element("old")])
        list.send([element("new")])
        XCTAssertEqual(seen, ["new"], "neither the value from before nor trimming counts")
        subscription.cancel()
    }

    func testConnectedAndActiveWakeTheEditor() {
        let center = NotificationCenter()
        var wakes = 0
        let subscription = RichDocumentHostSignals.wake(center: center).sink { wakes += 1 }
        func post(_ phase: LightweightBridgeConnectionStatus.Phase) {
            center.post(name: .lightweightBridgeConnectionStatusDidChange, object: nil,
                        userInfo: LightweightBridgeConnectionStatus(phase: phase, endpoint: "e").notificationUserInfo)
        }
        post(.reconnecting); post(.disconnected)
        XCTAssertEqual(wakes, 0)
        post(.connected)
        XCTAssertEqual(wakes, 1)
        center.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertEqual(wakes, 2)
        subscription.cancel()
    }
}
#endif
