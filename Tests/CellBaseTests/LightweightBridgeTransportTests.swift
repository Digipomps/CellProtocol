// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

private final class MockLightweightWebSocketClient: LightweightWebSocketClient, @unchecked Sendable {
    weak var delegate: LightweightWebSocketClientDelegate?

    private(set) var sentTexts: [String] = []
    private(set) var sentData: [Data] = []
    private(set) var pingCount = 0
    private(set) var connected = false
    private(set) var connectCount = 0
    private(set) var disconnectCount = 0
    private var pingResults: [Result<Void, Error>]

    init(pingResults: [Result<Void, Error>] = []) {
        self.pingResults = pingResults
    }

    func connect() async throws {
        connectCount += 1
        connected = true
        await delegate?.clientDidConnect(self)
    }

    func disconnect() async throws {
        disconnectCount += 1
        connected = false
        await delegate?.clientDidDisconnect(self, error: nil)
    }

    func send(text: String) async throws {
        sentTexts.append(text)
    }

    func send(data: Data) async throws {
        sentData.append(data)
    }

    func ping() async throws {
        pingCount += 1
        guard !pingResults.isEmpty else {
            return
        }
        switch pingResults.removeFirst() {
        case .success:
            return
        case .failure(let error):
            throw error
        }
    }

    func peerClosed(_ close: BridgePeerClose?) async {
        connected = false
        await delegate?.clientDidDisconnect(self, error: close)
    }

    func emit(command: BridgeCommand) async throws {
        let data = try command.cmd.hasPrefix("channelAuth") ? BridgeChannelAuthentication.encode(command) : JSONEncoder().encode(command)
        await delegate?.client(self, didReceive: data)
    }
}

private final class MockLightweightWebSocketClientSequence: @unchecked Sendable {
    private let lock = NSLock()
    private var clients: [MockLightweightWebSocketClient]

    init(_ clients: [MockLightweightWebSocketClient]) {
        self.clients = clients
    }

    func next() -> MockLightweightWebSocketClient {
        lock.lock()
        defer { lock.unlock() }
        if clients.count == 1, let client = clients.first {
            return client
        }
        return clients.removeFirst()
    }
}

private actor RecordingBridgeDelegate: BridgeDelegateProtocol {
    var consumedCommands: [BridgeCommand] = []
    var consumedResponses: [BridgeCommand] = []
    var sentSetValueStates: [(String, SetValueState)] = []
    var pushedErrors: [String] = []

    let uuid = "recording-bridge-delegate"

    func consumeCommand(command: BridgeCommand) async throws {
        consumedCommands.append(command)
    }

    func consumeResponse(command: BridgeCommand) async throws {
        consumedResponses.append(command)
    }

    func sendCommand(command: Command, identity: Identity, payload: ValueType?) async {
    }

    func sendSetValueState(for requestedKey: String, setValueState: SetValueState) async {
        sentSetValueStates.append((requestedKey, setValueState))
    }

    var peerCloses: [BridgePeerClose] = []
    private var pushObserver: (@Sendable () -> Void)?
    func observePush(_ observer: @escaping @Sendable () -> Void) { pushObserver = observer }

    func pushError(errorMessage: String?, error: Error?) async {
        pushedErrors.append(errorMessage ?? String(describing: error))
        if let close = error as? BridgePeerClose { peerCloses.append(close) }
        pushObserver?()
    }

    func ready() async throws {
    }
}

final class LightweightBridgeTransportTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousSecurityEventSink: CellSecurityEventSink?
    private var previousSendDataAsText = false

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousSecurityEventSink = CellBase.securityEventSink
        previousSendDataAsText = CellBase.sendDataAsText
        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.securityEventSink = nil
        CellBase.sendDataAsText = false
    }

    override func tearDown() {
        CellBase.defaultIdentityVault = previousVault
        CellBase.securityEventSink = previousSecurityEventSink
        CellBase.sendDataAsText = previousSendDataAsText
        super.tearDown()
    }

    func testCopiedRealLocalKeyOnCommandAndResponseNeverObtainsSigner() async throws {
        let previous = CellBase.defaultIdentityVault
        defer { CellBase.defaultIdentityVault = previous }
        let vault = MockIdentityVault(); CellBase.defaultIdentityVault = vault
        let local = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let descriptor = local.publicIdentitySnapshot()
        let challenge = try IdentitySigningChallenge.signingData(for: descriptor, trustedIdentity: local,
            domain: "bridge", resource: "probe", action: "checkIdentityOrigin", audience: "GeneralCell",
            nonce: Data(repeating: 9, count: 32))
        let signature = try await vault.signMessageForIdentity(messageData: challenge, identity: local)
        XCTAssertTrue(IdentityPublicKeySignatureVerifier.verify(signature: signature, messageData: challenge, identity: descriptor))
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: local)
        for name in ["get", "response"] {
            let command = BridgeCommand(cmd: name, identity: descriptor, payload: nil, cid: 1)
            try await socket.emit(command: command)
        }
        let commands = await delegate.consumedCommands
        let responses = await delegate.consumedResponses
        XCTAssertEqual(commands.count, 1); XCTAssertEqual(responses.count, 1)
        for command in commands + responses {
            let received = try XCTUnwrap(command.identity)
            XCTAssertEqual(received.signingPublicKeyFingerprint, local.signingPublicKeyFingerprint)
            let remoteVault = try XCTUnwrap(received.identityVault)
            XCTAssertTrue(remoteVault is BridgeIdentityVault)
            do { _ = try await remoteVault.signMessageForIdentity(messageData: challenge, identity: received); XCTFail("Borrowed local signing key") }
            catch {}
        }
        await transport.close()
    }

    func testCopiedLocalKeyWithoutDelegateStillCannotObtainSigner() async throws {
        let vault = MockIdentityVault(); CellBase.defaultIdentityVault = vault
        let local = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let socket = MockLightweightWebSocketClient(), transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: local)
        for name in ["get", "response"] {
            try await socket.emit(command: .init(cmd: name, identity: local.publicIdentitySnapshot(), payload: nil, cid: 1))
        }
        let remote = await transport.identityVault(for: local.publicIdentitySnapshot())
        XCTAssertTrue(remote is BridgeIdentityVault)
        let challenge = try IdentitySigningChallenge.signingData(for: local, trustedIdentity: local, domain: "bridge", resource: "probe", action: "checkIdentityOrigin", audience: "GeneralCell", nonce: Data(repeating: 8, count: 32))
        do { _ = try await remote.signMessageForIdentity(messageData: challenge, identity: local); XCTFail("Borrowed signer without delegate") } catch {}
        await transport.close()
    }

    func testMultiplexDecodedCommandAndResponseHaveProxyVaultBeforeBridgeBase() async throws {
        typealias A = BridgeChannelAuthentication
        let vault = MockIdentityVault(); CellBase.defaultIdentityVault = vault
        let local = await vault.identity(for: "local", makeNewIfNotFound: true)!
        let socket = MockLightweightWebSocketClient(), physical = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let target = try A.Endpoint(url: URL(string: "wss://bridge.example/cell")!, domain: "bridge")
        let observed = RecordingBridgeDelegate()
        let gate = try BridgeChannelTransport(underlying: physical, endpoint: target, limits: BridgeChannelLimits(), source: "one") { transport, _ in
            BridgeMultiplexServerSession(physicalTransport: transport) { _, _, _ in observed }
        }
        try await physical.setup(URL(string: target.audience)!, identity: local)
        let client = try BridgeChannelClientOperation(owner: local, endpoint: target)
        func auth(_ name: String, _ value: some Encodable) throws -> BridgeCommand {
            .init(cmd: name, payload: .string(String(decoding: try A.encode(value), as: UTF8.self)), cid: 0)
        }
        try await socket.emit(command: auth("channelAuthHello", client.hello))
        let challengeFrame = try JSONDecoder().decode(BridgeCommand.self, from: XCTUnwrap(socket.sentData.last))
        guard case let .string(challengeText) = challengeFrame.payload else { return XCTFail("Missing challenge") }
        let challenge = try A.decode(A.Challenge.self, from: Data(challengeText.utf8))
        try await socket.emit(command: auth("channelAuthProof", await client.sign(challenge)))
        XCTAssertEqual(gate.session.state, .authenticated)
        let channel = UUID().uuidString
        try await socket.emit(command: .init(cmd: "openChannel", identity: local.publicIdentitySnapshot(), payload: nil, cid: 1,
                                            protocolVersion: 2, channelID: channel, targetEndpoint: "Protected"))
        for name in ["get", "response"] {
            try await socket.emit(command: .init(cmd: name, identity: local.publicIdentitySnapshot(), payload: .string("value"), cid: 2,
                                                protocolVersion: 2, channelID: channel))
        }
        let commands = await observed.consumedCommands, responses = await observed.consumedResponses
        XCTAssertEqual(commands.count, 1); XCTAssertEqual(responses.count, 1)
        for command in commands + responses {
            let identity = try XCTUnwrap(command.identity)
            XCTAssertEqual(identity.signingPublicKeyFingerprint, local.signingPublicKeyFingerprint)
            XCTAssertTrue(identity.identityVault is BridgeIdentityVault, "Observed at mux delegate, before any BridgeBase sanitization")
            do { _ = try await identity.identityVault!.signMessageForIdentity(messageData: challenge.signingData, identity: identity); XCTFail("Borrowed local key") } catch {}
        }
        await gate.close()
    }

    func testSendDataUsesBinaryFramesByDefaultAndPerformsInitialPing() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)
        try await transport.sendData(Data("hello".utf8))

        XCTAssertEqual(socket.sentData, [Data("hello".utf8)])
        XCTAssertEqual(socket.sentTexts, [])
        XCTAssertEqual(socket.pingCount, 1)
    }

    func testSendDataUsesTextFramesWhenConfigured() async throws {
        CellBase.sendDataAsText = true

        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)
        try await transport.sendData(Data("hello".utf8))

        XCTAssertEqual(socket.sentTexts, ["hello"])
        XCTAssertEqual(socket.sentData, [])
        XCTAssertEqual(socket.pingCount, 1)
    }

    func testIncomingCommandAndResponseAreRoutedToDelegate() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)

        let request = BridgeCommand(cmd: Command.get.rawValue, identity: identity, payload: .string("ping"), cid: 1)
        let response = BridgeCommand(cmd: Command.response.rawValue, identity: identity, payload: .string("pong"), cid: 1)

        try await socket.emit(command: request)
        try await socket.emit(command: response)

        let consumedCommands = await delegate.consumedCommands
        let consumedResponses = await delegate.consumedResponses

        XCTAssertEqual(consumedCommands.count, 1)
        XCTAssertEqual(consumedResponses.count, 1)
        XCTAssertEqual(consumedCommands.first?.command, .get)
        XCTAssertEqual(consumedResponses.first?.command, .response)
        XCTAssertNotNil(consumedCommands.first?.identity?.identityVault)
        XCTAssertNotNil(consumedResponses.first?.identity?.identityVault)
    }

    func testOversizedInboundPayloadIsRejectedBeforeDecode() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let delegate = RecordingBridgeDelegate()
        let sink = InMemoryCellSecurityEventSink()
        CellBase.securityEventSink = sink
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)
        let oversized = Data(
            repeating: 0x20,
            count: BridgeInboundPayloadValidator.defaultMaximumBytes + 1
        )
        await transport.client(socket, didReceive: oversized)

        let consumedCommands = await delegate.consumedCommands
        let consumedResponses = await delegate.consumedResponses
        let pushedErrors = await delegate.pushedErrors
        XCTAssertTrue(consumedCommands.isEmpty)
        XCTAssertTrue(consumedResponses.isEmpty)
        XCTAssertEqual(pushedErrors, ["Rejected invalid bridge payload"])
        let events = await sink.snapshot()
        XCTAssertEqual(events.last?.reasonCode, CellSecurityReasonCode.bridgePayloadTooLarge)
        XCTAssertEqual(events.last?.resource.identifier, "lightweight-websocket")
    }

    func testDescriptorNeverFallsBackToDefaultIdentityVault() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)

        let returnedVault = await transport.identityVault(for: identity)
        XCTAssertTrue(returnedVault is BridgeIdentityVault)
    }

    func testVisitingIdentityUsesBridgeIdentityVaultWhenDelegateIsBridge() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let bridgeOwner = TestFixtures.makeIdentity(displayName: "bridge-owner")
        let bridge = try await BridgeBase(
            BridgeBase.Config(
                owner: bridgeOwner,
                transport: transport,
                connection: .outbound
            )
        )
        transport.setDelegate(bridge)

        let localIdentity = TestFixtures.makeIdentity(
            displayName: "local-owner",
            uuid: TestFixtures.fixedUUID1
        )
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: localIdentity)

        let visitingIdentity = TestFixtures.makeIdentity(
            displayName: "visiting-owner",
            uuid: TestFixtures.fixedUUID2
        )
        let returnedVault = await transport.identityVault(for: visitingIdentity)

        XCTAssertTrue(returnedVault is BridgeIdentityVault)
    }

    func testKnownLocalDescriptorKeepsBridgeVault() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let bridgeOwner = TestFixtures.makeIdentity(displayName: "bridge-owner")
        let bridge = try await BridgeBase(
            BridgeBase.Config(
                owner: bridgeOwner,
                transport: transport,
                connection: .outbound
            )
        )
        transport.setDelegate(bridge)

        let localIdentity = TestFixtures.makeIdentity(
            displayName: "local-owner",
            uuid: TestFixtures.fixedUUID1
        )
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: localIdentity)

        guard let knownLocalIdentity = await CellBase.defaultIdentityVault?.identity(
            for: "conference-organizer",
            makeNewIfNotFound: true
        ) else {
            XCTFail("Expected local conference organizer identity")
            return
        }

        let returnedVault = await transport.identityVault(for: knownLocalIdentity)

        XCTAssertTrue(returnedVault is BridgeIdentityVault)
    }

    func testSameUUIDDifferentKeyDoesNotUseLocalVault() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket })
        let bridgeOwner = TestFixtures.makeIdentity(displayName: "bridge-owner")
        let bridge = try await BridgeBase(
            BridgeBase.Config(
                owner: bridgeOwner,
                transport: transport,
                connection: .outbound
            )
        )
        transport.setDelegate(bridge)

        let localVault = try XCTUnwrap(CellBase.defaultIdentityVault)
        guard let localIdentity = await localVault.identity(for: "local-owner", makeNewIfNotFound: true) else {
            XCTFail("Expected local owner identity")
            return
        }
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: localIdentity)

        let forgedVault = MockIdentityVault()
        var forgedIdentity = Identity(
            localIdentity.uuid,
            displayName: "same-uuid-different-key",
            identityVault: forgedVault
        )
        await forgedVault.addIdentity(identity: &forgedIdentity, for: "same-uuid-different-key")

        let returnedVault = await transport.identityVault(for: forgedIdentity)

        XCTAssertTrue(returnedVault is BridgeIdentityVault)
    }

    func testLifecycleReactivationReconnectsAfterWakeFailure() async throws {
        let pingError = URLError(.networkConnectionLost)
        let firstSocket = MockLightweightWebSocketClient(pingResults: [.success(()), .failure(pingError)])
        let secondSocket = MockLightweightWebSocketClient(pingResults: [.success(())])
        let sequence = MockLightweightWebSocketClientSequence([firstSocket, secondSocket])

        let transport = LightweightBridgeTransport(
            connectionFactory: { _ in sequence.next() },
            keepAliveIntervalNanoseconds: 5_000_000_000,
            reconnectBaseDelayNanoseconds: 20_000_000,
            reconnectMaximumDelayNanoseconds: 20_000_000
        )
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)

        await transport.handleLifecycleReactivation(trigger: "wake")
        try await Task.sleep(nanoseconds: 120_000_000)
        try await transport.sendData(Data("after-wake".utf8))

        XCTAssertEqual(firstSocket.disconnectCount, 1)
        XCTAssertEqual(secondSocket.connectCount, 1)
        XCTAssertEqual(secondSocket.sentData, [Data("after-wake".utf8)])
        XCTAssertGreaterThanOrEqual(secondSocket.pingCount, 1)

        let pushedErrors = await delegate.pushedErrors
        XCTAssertTrue(pushedErrors.contains("Lightweight bridge wake health check failed; attempting reconnect"))
    }

    func testKeepAliveFailureReconnectsUsingFreshSocket() async throws {
        let pingError = URLError(.networkConnectionLost)
        let firstSocket = MockLightweightWebSocketClient(pingResults: [.success(()), .failure(pingError)])
        let secondSocket = MockLightweightWebSocketClient(pingResults: [.success(())])
        let sequence = MockLightweightWebSocketClientSequence([firstSocket, secondSocket])

        let transport = LightweightBridgeTransport(
            connectionFactory: { _ in sequence.next() },
            keepAliveIntervalNanoseconds: 50_000_000,
            reconnectBaseDelayNanoseconds: 20_000_000,
            reconnectMaximumDelayNanoseconds: 20_000_000
        )
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)

        let identity = TestFixtures.makeIdentity(displayName: "owner")
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: identity)

        try await Task.sleep(nanoseconds: 220_000_000)
        try await transport.sendData(Data("after-reconnect".utf8))

        XCTAssertEqual(firstSocket.disconnectCount, 1)
        XCTAssertEqual(secondSocket.connectCount, 1)
        XCTAssertEqual(secondSocket.sentData, [Data("after-reconnect".utf8)])
        XCTAssertGreaterThanOrEqual(secondSocket.pingCount, 1)

        let pushedErrors = await delegate.pushedErrors
        XCTAssertTrue(pushedErrors.contains("Lightweight bridge keepalive failed; attempting reconnect"))
    }

    /// purpose://korrespondanse-oppe-under-deploy.server-announces-restart: an announced
    /// restart (1012 + serverRestarting) reaches the delegate with its expected seconds.
    func testPeerCloseCodeAndReasonReachTheDelegate() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket },
            reconnectBaseDelayNanoseconds: 1_000_000_000_000, reconnectMaximumDelayNanoseconds: 1_000_000_000_000)
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: TestFixtures.makeIdentity(displayName: "owner"))

        let pushed = expectation(description: "delegate told")
        await delegate.observePush { pushed.fulfill() }
        let announced = BridgePeerClose(code: 1012, reasonData: BridgePeerClose.serverRestartingReason(expectedSeconds: 125))
        await socket.peerClosed(announced)
        await fulfillment(of: [pushed], timeout: 5)
        let closes = await delegate.peerCloses
        XCTAssertEqual(closes, [announced])
        XCTAssertTrue(closes.first?.isServerRestarting ?? false)
        XCTAssertEqual(closes.first?.expectedSeconds, 125)
        await transport.close()
    }

    /// A drop without a close frame still gives no BridgePeerClose (as before).
    func testDisconnectWithoutCloseFrameGivesNoPeerClose() async throws {
        let socket = MockLightweightWebSocketClient()
        let transport = LightweightBridgeTransport(connectionFactory: { _ in socket },
            reconnectBaseDelayNanoseconds: 1_000_000_000_000, reconnectMaximumDelayNanoseconds: 1_000_000_000_000)
        let delegate = RecordingBridgeDelegate()
        transport.setDelegate(delegate)
        try await transport.setup(URL(string: "wss://bridge.example/cell")!, identity: TestFixtures.makeIdentity(displayName: "owner"))

        let told = expectation(description: "delegate told")
        await delegate.observePush { told.fulfill() }
        await socket.peerClosed(nil)
        await fulfillment(of: [told], timeout: 5)
        let pushed = await delegate.pushedErrors
        XCTAssertEqual(pushed.count, 1)
        let closes = await delegate.peerCloses
        XCTAssertEqual(closes, [])
        await transport.close()
    }
}
