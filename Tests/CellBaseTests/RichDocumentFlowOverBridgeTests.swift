// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

#if os(macOS)
import Combine
import XCTest
@testable import CellApple
@_spi(HAVENRuntime) @testable import CellBase

/// Does a document cell's `document.change` reach the editor's host?
/// document cell -> server bridge -> client bridge -> Porthole -> flowElements.
final class RichDocumentFlowOverBridgeTests: XCTestCase {
    private final class PairedTransport: BridgeTransportProtocol {
        weak var peer: BridgeDelegateProtocol?
        static func new() -> BridgeTransportProtocol { PairedTransport() }
        func setDelegate(_ delegate: BridgeDelegateProtocol) {}
        func setup(_ endpointURL: URL, identity: Identity) async throws {}
        func identityVault(for identity: Identity?) async -> IdentityVaultProtocol { CellBase.defaultIdentityVault! }
        func sendData(_ data: Data) async throws {
            let command = try JSONDecoder().decode(BridgeCommand.self, from: data)
            command.identity?.identityVault = CellBase.defaultIdentityVault
            if command.command == .response { try await peer?.consumeResponse(command: command) }
            else { try await peer?.consumeCommand(command: command) }
        }
    }

    private struct Route {
        let owner: Identity
        let document: GeneralCell
        let client: BridgeBase
        let server: BridgeBase
        let porthole: GeneralCell
        let viewModel: PortholeViewModel
        let subscription: AnyCancellable
        let ended: Ended
    }
    private final class Ended: @unchecked Sendable {
        private let lock = NSLock(); private var value = false
        var isSet: Bool { lock.withLock { value } }
        func set() { lock.withLock { value = true } }
    }

    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault; previousResolver = CellBase.defaultCellResolver
    }
    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault; CellBase.defaultCellResolver = previousResolver
        super.tearDown()
    }

    private func route() async throws -> Route {
        let vault = MockIdentityVault()
        CellBase.defaultIdentityVault = vault
        let found = await vault.identity(for: "document-flow", makeNewIfNotFound: true)
        let owner = try XCTUnwrap(found)
        let document = await GeneralCell(owner: owner)
        let resolver = MockCellResolver()
        CellBase.defaultCellResolver = resolver
        try await resolver.registerNamedEmitCell(name: "Document", emitCell: document, scope: .template, identity: owner)
        let client = try await BridgeBase(.init(owner: owner, transport: PairedTransport(), connection: .outbound,
            identityProofScopes: [.init(domain: document.identityDomain, resource: document.uuid)]))
        let server = try await BridgeBase(.init(owner: owner, transport: PairedTransport(),
            connection: .inbound(publisherUuid: "Document"), inboundPublisherLookupIdentity: owner))
        try await openChannel(from: client, to: server, principal: owner)

        let porthole = await GeneralCell(owner: owner)
        let state = try await porthole.attach(emitter: client, label: "document", requester: owner)
        XCTAssertEqual(state, .connected)
        try await porthole.absorbFlow(label: "document", requester: owner)
        let viewModel = await MainActor.run { PortholeViewModel() }
        await viewModel.initializationTask?.value
        let ended = Ended()
        let subscription = try await porthole.flow(requester: owner)
            .sink(receiveCompletion: { _ in ended.set() }, receiveValue: { element in
                Task { @MainActor in viewModel.appendFlowELement(element) }
            })
        return Route(owner: owner, document: document, client: client, server: server, porthole: porthole,
                     viewModel: viewModel, subscription: subscription, ended: ended)
    }

    /// New transports each time: the fixture wraps the bridge's current transport,
    /// so reusing it would send the new channel through the closed one.
    private func openChannel(from client: BridgeBase, to server: BridgeBase, principal: Identity) async throws {
        let outgoing = PairedTransport(), incoming = PairedTransport()
        outgoing.peer = server; incoming.peer = client
        try await client.setTransport(outgoing, connection: .outbound)
        try await server.setTransport(incoming, connection: .inbound(publisherUuid: "Document"))
        for end in [client, server] { try await authenticateBridgeFixture(end, principal: principal) }
    }

    private func announce(_ id: String, on route: Route) {
        var element = FlowElement(id: id, title: "document.delta", content: .object(["revision": .integer(1)]),
                                  properties: .init(type: .event, contentType: .object))
        element.topic = "document.change"
        route.document.pushFlowElement(element, requester: route.owner)
    }

    /// True as soon as the view model publishes the element.
    private func arrives(_ id: String, on route: Route, within seconds: TimeInterval) async -> Bool {
        let arrived = XCTestExpectation(description: id)
        arrived.assertForOverFulfill = false
        let watch = await MainActor.run {
            route.viewModel.$flowElements.sink { if $0.contains(where: { $0.id == id && $0.topic == "document.change" }) { arrived.fulfill() } }
        }
        announce(id, on: route)
        let result = await XCTWaiter().fulfillment(of: [arrived], timeout: seconds)
        watch.cancel()
        return result == .completed
    }

    // test.native.flow-etter-brudd, part 1
    func testDocumentChangeReachesTheHostWhileTheChannelLives() async throws {
        let route = try await route()
        let first = await arrives("first", on: route, within: 5)
        XCTAssertTrue(first)
        let second = await arrives("second", on: route, within: 5)
        XCTAssertTrue(second)
    }

    // test.native.flow-etter-brudd, part 2: the channel ends exactly as when its
    // 300 s are over, and a new authenticated channel is put on the same bridges.
    func testDocumentChangeReachesTheHostAfterTheChannelWasReplaced() async throws {
        let begun = Date()
        func step(_ name: String) { print("MAALING \(name): \(String(format: "%.2f", Date().timeIntervalSince(begun))) s") }
        let route = try await route()
        step("satt opp")
        let before = await arrives("before", on: route, within: 5)
        XCTAssertTrue(before)
        step("foer bytte")
        for end in [route.client, route.server] {
            let session = try XCTUnwrap(end.transport?.channelSession)
            await end.channelDidClose(session)
        }
        try await openChannel(from: route.client, to: route.server, principal: route.owner)
        step("ny kanal")
        let after = await arrives("after", on: route, within: 5)
        step("etter bytte")

        // Control: the new channel itself carries Flow to someone who subscribes now.
        let newcomer = await GeneralCell(owner: route.owner)
        let attached = try await newcomer.attach(emitter: route.client, label: "document", requester: route.owner)
        XCTAssertEqual(attached, .connected)
        try await newcomer.absorbFlow(label: "document", requester: route.owner)
        let heard = XCTestExpectation(description: "control")
        heard.assertForOverFulfill = false
        let watch = try await newcomer.flow(requester: route.owner)
            .sink(receiveCompletion: { _ in }, receiveValue: { if $0.id == "control" { heard.fulfill() } })
        announce("control", on: route)
        let control = await XCTWaiter().fulfillment(of: [heard], timeout: 5) == .completed
        watch.cancel()
        step("kontroll")
        print("MAALING flow-etter-brudd: etter=\(after) kontroll=\(control) porthole-flow-avsluttet=\(route.ended.isSet)")
        XCTAssertTrue(control, "the new channel must work, or this test says nothing about the old subscription")
        // KNOWN DEFECT, measured 2026-12-29: a cell that subscribed before the channel
        // was replaced hears nothing afterwards, and is not told. Strict: this turns
        // red when the bridge is fixed, and must then become a plain assertion.
        // RichDocumentEditorModel must not be released without that fix.
        XCTExpectFailure("The bridge does not resume Flow subscriptions on a new channel (B2)") {
            XCTAssertTrue(after, "Flow must continue without the user doing anything (B2)")
        }
    }
}
#endif
