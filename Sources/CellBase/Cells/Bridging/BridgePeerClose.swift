// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The WebSocket close frame a peer sent (RFC 6455 §5.5.1), kept so a reader
/// can tell an announced restart from a fault. Wire contract
/// `haven.bridge.close.v1`: code 1012 ("Service Restart") with the UTF-8 JSON
/// reason `{"r":"serverRestarting","s":<expected seconds>}`; `s` is left out
/// when the server does not know it. Any other close keeps its code and has no
/// restart meaning. The reason is at most 123 bytes by RFC 6455.
public struct BridgePeerClose: Error, Equatable, Sendable {
    public static let serviceRestartCode = 1012
    public static let serverRestarting = "serverRestarting"
    public static let maximumReasonBytes = 123
    public static let expectedSecondsRange = 1...3600

    public let code: Int
    /// `r` of the reason, or nil when the reason was empty or not the contract's JSON.
    public let reason: String?
    /// `s` of the reason, inside `expectedSecondsRange`, else nil.
    public let expectedSeconds: Int?

    public init(code: Int, reason: String? = nil, expectedSeconds: Int? = nil) {
        self.code = code
        self.reason = reason
        self.expectedSeconds = expectedSeconds.flatMap { Self.expectedSecondsRange.contains($0) ? $0 : nil }
    }

    /// Reads a received close frame. A reason that is not the contract's JSON is ignored.
    public init(code: Int, reasonData: Data?) {
        var reason: String?
        var seconds: Int?
        if let reasonData, !reasonData.isEmpty, reasonData.count <= Self.maximumReasonBytes,
           let object = try? JSONSerialization.jsonObject(with: reasonData) as? [String: Any] {
            reason = object["r"] as? String
            seconds = (object["s"] as? NSNumber)?.intValue
        }
        self.init(code: code, reason: reason, expectedSeconds: seconds)
    }

    /// True only for code 1012 with `r = serverRestarting`.
    public var isServerRestarting: Bool {
        code == Self.serviceRestartCode && reason == Self.serverRestarting
    }

    /// The reason bytes a server sends with code 1012 before it stops.
    public static func serverRestartingReason(expectedSeconds: Int?) -> Data {
        var text = "{\"r\":\"\(serverRestarting)\""
        if let seconds = expectedSeconds, expectedSecondsRange.contains(seconds) { text += ",\"s\":\(seconds)" }
        return Data((text + "}").utf8)
    }

    /// The close a URLSession task reports. A plain normal closure without a
    /// reason, and "no status" codes, carry no information and give nil, so
    /// readers that saw no error before still see none.
    static func received(code: Int, reason: Data?) -> BridgePeerClose? {
        let empty = reason?.isEmpty ?? true
        if empty && (code == 1000 || code == 1005 || code == 1006 || code == 0) { return nil }
        return BridgePeerClose(code: code, reasonData: reason)
    }
}
