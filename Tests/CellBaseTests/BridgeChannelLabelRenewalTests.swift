// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@_spi(HAVENRuntime) @testable import CellBase

final class BridgeChannelLabelRenewalTests: XCTestCase {
    func testBoundLabelKeepsItsFeedAndNeverReplaysInitializationAcrossRenewal() async throws {
        let previousResolver = CellBase.defaultCellResolver
        let previousVault = CellBase.defaultIdentityVault
        defer {
            CellBase.defaultCellResolver = previousResolver
            CellBase.defaultIdentityVault = previousVault
        }
        let clientVault = MockIdentityVault()
        let serverVault = MockIdentityVault()
        let existing = await clientVault.identity(for: "requester", makeNewIfNotFound: true)
        let requester = try XCTUnwrap(existing)
        var serverOwner = Identity(UUID().uuidString, displayName: "server", identityVault: serverVault)
        await serverVault.addIdentity(identity: &serverOwner, for: "server")
        CellBase.defaultIdentityVault = serverVault
        let hostOwner = serverOwner
        let publisher = await GeneralCell(owner: requester.publicIdentitySnapshot())
        await publisher.addInterceptForGet(requester: requester, key: "descriptor") { _, _ in .string("agent") }
        await publisher.addInterceptForSet(requester: requester, key: "initialize") { _, value, _ in value }
        let lookup = MockCellResolver()
        CellBase.defaultCellResolver = lookup
        try await lookup.registerNamedEmitCell(name: "Agent", emitCell: publisher, scope: .template, identity: serverOwner)
        let host = await GeneralCell(owner: requester)
        let url = try XCTUnwrap(URL(string: "wss://bridge.example/bridgehead/Agent/client"))
        let endpoint = try BridgeChannelAuthentication.Endpoint(url: url, domain: "bridge")
        let clientWire = RenewalWire()
        let serverWire = RenewalWire()
        clientWire.peer = serverWire
        serverWire.peer = clientWire
        let clock = LabelLeaseClock()
        let server = try BridgeChannelTransport(
            underlying: serverWire, endpoint: endpoint, limits: BridgeChannelLimits(), source: "label-test",
            monotonic: { clock.now }
        ) { gate, _ in
            let inbound = try await BridgeBase(.init(owner: hostOwner, transport: gate,
                connection: .inbound(publisherUuid: "Agent"), inboundPublisherLookupIdentity: hostOwner))
            try await inbound.setTransport(gate, connection: .inbound(publisherUuid: "Agent"))
            return inbound
        }
        let gate = try BridgeChannelTransport(underlying: clientWire, endpoint: endpoint)
        let bridge = try await BridgeBase(.init(owner: requester, transport: gate, connection: .outbound,
            identityProofScopes: [.init(domain: publisher.identityDomain, resource: publisher.uuid)]))
        try await bridge.setTransport(gate, connection: .outbound)
        try await gate.setup(url, identity: requester)
        do {
            // Same attachment path as loading a Porthole configuration with a prefetched remote reference.
            var ref = CellReference(endpoint: url.absoluteString, subscribeFeed: true, label: "agent")
            ref.addKeyAndValue(.init(key: "initialize", value: .string("once")))
            try await CellResolver.sharedInstance.loadCell(from: ref, into: host, using: CellClusterFacilitator(),
                requester: requester, preresolved: Task { bridge as Emit })
            let firstValue = try await host.get(keypath: "agent.descriptor", requester: requester)
            XCTAssertEqual(firstValue, .string("agent"))
            let before = expectation(description: "label feed before renewal")
            let after = expectation(description: "same label feed after renewal")
            let subscription = try await host.flow(requester: requester).sink(receiveCompletion: { _ in }, receiveValue: { event in
                if event.title == "before" { before.fulfill() }
                if event.title == "after" { after.fulfill() }
            })
            defer { subscription.cancel() }
            publisher.pushFlowElement(Self.event("before"), requester: requester)
            await fulfillment(of: [before], timeout: 3)

            let firstExpiry = try XCTUnwrap(server.session.expiresAt)
            clock.advance(BridgeChannelAuthentication.channelLifetime - BridgeChannelAuthentication.renewalLeadTime)
            try await gate.renewInPlace(identity: requester)
            clock.advance(BridgeChannelAuthentication.renewalLeadTime + 1)
            // The original monotonic deadline is behind us, while the signed lease remains active.
            XCTAssertGreaterThan(try XCTUnwrap(server.session.expiresAt), firstExpiry)
            try server.session.check(identity: requester)
            let retained = await host.getEmitterWithLabel("agent", requester: requester)
            XCTAssertTrue(retained === bridge)
            let secondValue = try await host.get(keypath: "agent.descriptor", requester: requester)
            XCTAssertEqual(secondValue, .string("agent"))
            publisher.pushFlowElement(Self.event("after"), requester: requester)
            await fulfillment(of: [after], timeout: 3)
            XCTAssertEqual(clientWire.snapshot.filter { $0.command == .feed }.count, 1)
            XCTAssertEqual(clientWire.snapshot.filter { $0.command == .set }.count, 1)
            XCTAssertEqual(clientWire.snapshot.filter { $0.cmd == "channelAuthHello" }.count, 1)
            XCTAssertFalse(clientWire.isClosed)

            await gate.pushError(errorMessage: nil, error: URLError(.networkConnectionLost))
            XCTAssertFalse(bridge.hasAuthenticatedChannel)
            XCTAssertTrue(clientWire.isClosed)
            do {
                _ = try await host.set(keypath: "agent.initialize", value: .string("must fail"), requester: requester)
                XCTFail("A retained label must surface an unexpected disconnect")
            } catch {}
            XCTAssertEqual(clientWire.snapshot.filter { $0.command == .set }.count, 1)
            XCTAssertEqual(clientWire.snapshot.filter { $0.cmd == "channelAuthHello" }.count, 1)
        } catch {
            await gate.close()
            await server.close()
            throw error
        }
        await gate.close()
        await server.close()
    }

    private static func event(_ name: String) -> FlowElement {
        FlowElement(title: name, content: .string(name), properties: .init(type: .event, contentType: .string))
    }
}

private final class LabelLeaseClock: @unchecked Sendable {
    private let lock = NSLock()
    private var time: TimeInterval = 0
    var now: TimeInterval { lock.withLock { time } }
    func advance(_ seconds: TimeInterval) { lock.withLock { time += seconds } }
}
