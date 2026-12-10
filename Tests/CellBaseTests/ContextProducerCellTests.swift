// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@_spi(HAVENRuntime) @testable import CellBase
@testable import CellApple

final class ContextProducerCellTests: XCTestCase {
    private var oldVault: IdentityVaultProtocol?
    private var oldRoot: String?
    private var oldDebug = false
    private var testRoot: URL!
    override func setUpWithError() throws {
        oldVault = CellBase.defaultIdentityVault; oldRoot = CellBase.documentRootPath
        oldDebug = CellBase.debugValidateAccessForEverything
        CellBase.debugValidateAccessForEverything = false
        testRoot = FileManager.default.temporaryDirectory.appendingPathComponent("context-producer-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: testRoot, withIntermediateDirectories: true)
        CellBase.documentRootPath = testRoot.path
    }
    override func tearDownWithError() throws {
        CellBase.defaultIdentityVault = oldVault; CellBase.documentRootPath = oldRoot
        CellBase.debugValidateAccessForEverything = oldDebug
        try FileManager.default.removeItem(at: testRoot)
    }
    private func owner() async -> Identity {
        let vault = MockIdentityVault(); CellBase.defaultIdentityVault = vault
        return await vault.identity(for: "private", makeNewIfNotFound: true)!
    }
    private func observation(_ cell: GeneralCell, _ owner: Identity) async throws -> ContextObservation {
        try ContextCodec.decode(await cell.get(keypath: "context.observation", requester: owner), as: ContextObservation.self)
    }
    private func select(_ cell: GeneralCell, _ owner: Identity, _ labels: [String], until: Date) async throws {
        let reply = try await cell.set(keypath: "context.select", value: ContextCodec.encode(ContextSelection(labels: labels, validUntil: until)), requester: owner)
        guard case let .object(object)? = reply, case .string("ok")? = object["status"] else {
            XCTFail("Selection failed: \(String(describing: reply))"); return
        }
    }
    func testOwnerSelectionEmitsPersistedObservationAndRestoresSameID() async throws {
        let identity = await owner()
        let source = await PlaceContextCell(owner: identity)
        let expected = expectation(description: "semantic source event")
        let received = ObservationBox()
        let feed = try await source.flow(requester: identity).sink(receiveCompletion: { _ in }, receiveValue: { event in
            guard event.topic == "context.observation.changed", case let .object(object) = event.content,
                  let value = try? ContextCodec.decode(.object(object), as: ContextObservation.self) else { return }
            received.set(value); expected.fulfill()
        })
        defer { feed.cancel() }
        let expiry = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600)
        try await select(source, identity, ["home"], until: expiry)
        await fulfillment(of: [expected], timeout: 3)
        let current = try await observation(source, identity)
        XCTAssertEqual(received.get(), current)
        let restored = try JSONDecoder().decode(PlaceContextCell.self, from: JSONEncoder().encode(source))
        let bound = await restored.bindStoredOwnerToRuntimeIdentity(identity)
        XCTAssertTrue(bound); XCTAssertEqual(restored.uuid, source.uuid)
        let readback = try await observation(restored, identity)
        XCTAssertEqual(readback, current)
    }
    func testOtherIdentityCannotReadOrSelect() async throws {
        let identity = await owner()
        let other = await CellBase.defaultIdentityVault!.identity(for: "other", makeNewIfNotFound: true)!
        let source = await SocialPresenceContextCell(owner: identity)
        let expiry = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600)
        try await select(source, identity, ["physical:family"], until: expiry)
        do {
            let reply = try await source.set(keypath: "context.select", value: ContextCodec.encode(ContextSelection(labels: ["digital:stranger"], validUntil: expiry)), requester: other)
            guard case .string("denied")? = reply else { return XCTFail("Unauthorized selection was not denied") }
        } catch { /* Runtime admission can reject before the handler. */ }
        do {
            let reply = try await source.get(keypath: "context", requester: other)
            guard case .string("denied") = reply else { return XCTFail("Unauthorized read was not denied") }
        } catch { /* Runtime admission can reject before the handler. */ }
        let current = try await observation(source, identity)
        XCTAssertEqual(current.labels, ["physical:family"])
    }
    func testStorageFailureNeverAcknowledgesOrReplacesSelection() async throws {
        let identity = await owner()
        let source = await PlaceContextCell(owner: identity)
        let expiry = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600)
        try await select(source, identity, ["home"], until: expiry)
        let badRoot = testRoot.appendingPathComponent("file-not-directory")
        try Data("occupied".utf8).write(to: badRoot)
        CellBase.documentRootPath = badRoot.path
        let reply = try await source.set(keypath: "context.select", value: ContextCodec.encode(ContextSelection(labels: ["office"], validUntil: expiry)), requester: identity)
        guard case let .object(object)? = reply, case .string("error")? = object["status"] else { return XCTFail("Storage failure acknowledged") }
        CellBase.documentRootPath = testRoot.path
        let current = try await observation(source, identity)
        XCTAssertEqual(current.labels, ["home"])
        XCTAssertEqual(current.revision, 1)
    }
    func testBoundaryEmitsExpiryWithoutAReadOrPolling() async throws {
        let identity = await owner()
        let source = await SocialPresenceContextCell(owner: identity)
        let expired = expectation(description: "presence expired automatically")
        let feed = try await source.flow(requester: identity).sink(receiveCompletion: { _ in }, receiveValue: { event in
            guard event.topic == "context.observation.changed", case let .object(object) = event.content,
                  let value = try? ContextCodec.decode(.object(object), as: ContextObservation.self), value.transition == "left" else { return }
            XCTAssertTrue(value.labels.isEmpty); expired.fulfill()
        })
        defer { feed.cancel() }
        let expiry = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 2)
        try await select(source, identity, ["digital:meeting"], until: expiry)
        await fulfillment(of: [expired], timeout: 5)
    }
    func testTimeRhythmConfigThroughCellContract() async throws {
        let identity = await owner()
        let source = await TimeRhythmContextCell(owner: identity)
        let configuration = ContextRhythm(timeZone: "Europe/Oslo", windows: [])
        let reply = try await source.set(keypath: "context.configure", value: ContextCodec.encode(configuration), requester: identity)
        guard case let .object(object)? = reply, case .string("ok")? = object["status"] else { return XCTFail("Configure failed") }
        let current = try await observation(source, identity)
        XCTAssertEqual(current.configurationRevision, 1)
        XCTAssertTrue(current.labels.isEmpty)
        XCTAssertGreaterThan(current.validUntil, Date())
        let configured = try await source.get(keypath: "context.rhythm", requester: identity)
        XCTAssertEqual(try ContextCodec.decode(configured, as: ContextRhythm.self), configuration)
    }
    func testActualProducerFlowUpdatesPerspectiveWithoutDebugBypass() async throws {
        let identity = await owner()
        let oldResolver = CellBase.defaultCellResolver
        defer { CellBase.defaultCellResolver = oldResolver }
        let resolver = MockCellResolver(); CellBase.defaultCellResolver = resolver
        let source = await PlaceContextCell(owner: identity)
        try await resolver.registerNamedEmitCell(name: source.uuid, emitCell: source, scope: .scaffoldUnique, identity: identity)
        let perspective = await PerspectiveCell(owner: identity)
        let goal = GoalDefinition(goalID: "home", purposeRef: "purpose://family", title: "Home", description: "At home",
            lifecycle: .continuous, evaluatorKind: .statePredicate, evidenceSources: [.init(sourceID: "place")],
            predicate: .init(kind: "contains-label", sourceID: "place", expected: "home"))
        let configuration = ContextConfiguration(sources: [.init(sourceID: "place", endpoint: "cell:///" + source.uuid)],
            rules: [.init(id: "home", definition: goal, label: "home")])
        let reply = try await perspective.set(keypath: "perspective.context.configure", value: ContextCodec.encode(configuration), requester: identity)
        guard case let .object(object)? = reply, case .string("ok")? = object["status"] else { return XCTFail("Perspective binding failed: \(String(describing: reply))") }
        let changed = expectation(description: "Perspective receives home from producer")
        let feed = try await perspective.flow(requester: identity).sink(receiveCompletion: { _ in }, receiveValue: { event in
            guard event.topic == "perspective.context.changed", case let .object(object) = event.content,
                  let decision = try? ContextCodec.decode(.object(object), as: ContextDecision.self), decision.labels == ["home"] else { return }
            changed.fulfill()
        })
        defer { feed.cancel() }
        try await select(source, identity, ["home"], until: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600))
        await fulfillment(of: [changed], timeout: 3)
        let state = try await perspective.get(keypath: "perspective.context.state", requester: identity)
        XCTAssertEqual(try ContextCodec.decode(state, as: ContextDecision.self).labels, ["home"])
    }
    func testMissingCommittedStorageFailsClosedOnRestore() async throws {
        let identity = await owner()
        let source = await PlaceContextCell(owner: identity)
        try await select(source, identity, ["home"], until: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600))
        let restored = try JSONDecoder().decode(PlaceContextCell.self, from: JSONEncoder().encode(source))
        _ = await restored.bindStoredOwnerToRuntimeIdentity(identity)
        let path = testRoot.appendingPathComponent("ContextProducers").appendingPathComponent(source.uuid + ".json")
        try FileManager.default.removeItem(at: path)
        do { _ = try await restored.get(keypath: "context", requester: identity); XCTFail("Lost committed state accepted as new") }
        catch { /* The encoded revision requires the same durable record. */ }
        XCTAssertFalse(FileManager.default.fileExists(atPath: path.path))
    }
    func testCorruptStorageFailsClosedOnRestore() async throws {
        let identity = await owner()
        let source = await PlaceContextCell(owner: identity)
        try await select(source, identity, ["home"], until: Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970) + 3600))
        let restored = try JSONDecoder().decode(PlaceContextCell.self, from: JSONEncoder().encode(source))
        _ = await restored.bindStoredOwnerToRuntimeIdentity(identity)
        let path = testRoot.appendingPathComponent("ContextProducers").appendingPathComponent(source.uuid + ".json")
        try Data("corrupt".utf8).write(to: path)
        do { _ = try await restored.get(keypath: "context", requester: identity); XCTFail("Corrupt state accepted as empty") }
        catch { /* Fail closed, preserving the corrupt bytes. */ }
        XCTAssertEqual(try Data(contentsOf: path), Data("corrupt".utf8))
    }
}
private final class ObservationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value: ContextObservation?
    func set(_ newValue: ContextObservation) { lock.lock(); defer { lock.unlock() }; value = newValue }
    func get() -> ContextObservation? { lock.lock(); defer { lock.unlock() }; return value }
}
