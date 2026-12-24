// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Local login requires a live signing identity. A public descriptor alone
/// cannot log in. Never treat a configured external endpoint as local proof.
public struct LoginCondition: Codable, Condition {
    public var uuid: String
    public var name: String
    public var loginEndpoint: String
    public var type: Int = 0

    public init() {
        uuid = UUID().uuidString
        name = "Signed-in identity"
        loginEndpoint = ""
    }

    public func isMet(context: ConnectContext) async -> ConditionState {
        guard loginEndpoint.isEmpty, type == 0,
              let target = try? await context.target as? GeneralCell,
              let identity = context.identity, !identity.uuid.isEmpty else { return .unmet }
        return await target.verifyRequesterIdentityControl(identity) ? .met : .unmet
    }

    public func resolve(context: ConnectContext) async {}
}
