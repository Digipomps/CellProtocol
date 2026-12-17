// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

/// purpose://korrespondanse-oppe-under-deploy.server-announces-restart (transport part):
/// the close code and reason a server sends reach the bridge's reader.
final class BridgePeerCloseTests: XCTestCase {
    func testServerRestartingReasonRoundTripsWithinTheFrameLimit() throws {
        let data = BridgePeerClose.serverRestartingReason(expectedSeconds: 180)
        XCTAssertLessThanOrEqual(data.count, BridgePeerClose.maximumReasonBytes)
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"r":"serverRestarting","s":180}"#)
        let close = BridgePeerClose(code: 1012, reasonData: data)
        XCTAssertTrue(close.isServerRestarting)
        XCTAssertEqual(close.expectedSeconds, 180)
    }

    func testUnknownOrOutOfRangeSecondsAreLeftOut() {
        XCTAssertEqual(String(decoding: BridgePeerClose.serverRestartingReason(expectedSeconds: nil), as: UTF8.self), #"{"r":"serverRestarting"}"#)
        XCTAssertEqual(String(decoding: BridgePeerClose.serverRestartingReason(expectedSeconds: 0), as: UTF8.self), #"{"r":"serverRestarting"}"#)
        let close = BridgePeerClose(code: 1012, reasonData: Data(#"{"r":"serverRestarting","s":99999}"#.utf8))
        XCTAssertTrue(close.isServerRestarting)
        XCTAssertNil(close.expectedSeconds)
    }

    func testOtherClosesHaveNoRestartMeaning() {
        XCTAssertFalse(BridgePeerClose(code: 1001, reasonData: BridgePeerClose.serverRestartingReason(expectedSeconds: 10)).isServerRestarting)
        XCTAssertFalse(BridgePeerClose(code: 1012, reasonData: Data("going down".utf8)).isServerRestarting)
        XCTAssertFalse(BridgePeerClose(code: 1012, reasonData: nil).isServerRestarting)
        XCTAssertFalse(BridgePeerClose(code: 1008, reasonData: Data(#"{"r":"policy"}"#.utf8)).isServerRestarting)
    }

    func testAPlainNormalClosureCarriesNoInformation() {
        XCTAssertNil(BridgePeerClose.received(code: 1000, reason: nil))
        XCTAssertNil(BridgePeerClose.received(code: 1006, reason: Data()))
        XCTAssertEqual(BridgePeerClose.received(code: 1012, reason: nil), BridgePeerClose(code: 1012))
        XCTAssertEqual(BridgePeerClose.received(code: 1012, reason: BridgePeerClose.serverRestartingReason(expectedSeconds: 30)),
                       BridgePeerClose(code: 1012, reason: "serverRestarting", expectedSeconds: 30))
    }

    func testChannelKeepsTheCloseItWasEndedWith() async throws {
        let endpoint = try BridgeChannelAuthentication.Endpoint(
            url: XCTUnwrap(URL(string: "wss://bridge.example/bridgehead/Protected/client")), domain: "bridge")
        let gate = try BridgeChannelTransport(underlying: MockBridgeTransport(), endpoint: endpoint)
        XCTAssertNil(gate.peerClose)
        let close = BridgePeerClose(code: 1012, reason: BridgePeerClose.serverRestarting, expectedSeconds: 60)
        await gate.pushError(errorMessage: "Lightweight bridge disconnected; attempting reconnect", error: close)
        XCTAssertEqual(gate.peerClose, close)
    }

    func testChannelIgnoresOtherErrors() async throws {
        let endpoint = try BridgeChannelAuthentication.Endpoint(
            url: XCTUnwrap(URL(string: "wss://bridge.example/bridgehead/Protected/client")), domain: "bridge")
        let gate = try BridgeChannelTransport(underlying: MockBridgeTransport(), endpoint: endpoint)
        await gate.pushError(errorMessage: "x", error: URLError(.networkConnectionLost))
        XCTAssertNil(gate.peerClose)
    }
}
