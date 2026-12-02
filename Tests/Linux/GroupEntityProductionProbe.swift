// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if ATTEMPT_AUTHORITY_BYPASS
@_spi(Testing) @_spi(CellRuntimeRecovery) @_spi(HAVENRuntime) import CellBase
#else
import CellBase
#endif

// A production module, built without package access, as a host's own
// target is. It can make a group host only with the system's clock. The
// clocked test host is CellBaseTestSupport's alone: with
// ATTEMPT_AUTHORITY_BYPASS this file must not compile, even with every SPI
// group CellBase has imported.
func makeProductionGroupHost(
    resolver: CellResolver,
    identityVault: IdentityVaultProtocol,
    nodeOwner: Identity,
    adapters: GroupHostAdapters
) async throws -> GroupEntityHost {
    try await GroupEntityHost(
        resolver: resolver, identityVault: identityVault, nodeOwner: nodeOwner, adapters: adapters)
}

// A consumer of a group's roles, as a production module writes it: a
// mirror of the group it trusts, and the per-operation check right before a
// write, both through public API only.
func makeProductionStatusMirror(
    host: GroupEntityHost,
    anchor: GroupAnchor,
    issuerDID: String,
    endpoint: String
) async throws -> GroupStatusMirror {
    let mirror = try host.statusMirror(of: GroupTrustedIssuer(anchor: anchor, issuerDID: issuerDID), from: endpoint)
    await mirror.start()
    return mirror
}

func writeIfTheRoleHolds(
    _ credential: VCClaim,
    requester: Identity,
    requirement: GroupRoleRequirement,
    write: @escaping @Sendable (Int?) throws -> Void
) async throws {
    // The re-check as the last await, then a synchronous write.
    let status = await GroupCredentialStatusCheck.check(credential, presentedBy: requester, requirement: requirement)
    guard status.isValid else { throw GroupCredentialNotValid(status: status) }
    // Or the fence: no status list lands between the decision and the write.
    try await GroupCredentialStatusCheck.performIfValid(
        credential, presentedBy: requester, requirement: requirement
    ) { status in
        try write(status.sequence)
    }
}

#if ATTEMPT_AUTHORITY_BYPASS
func attemptClockedGroupHostFromProduction(
    resolver: CellResolver,
    identityVault: IdentityVaultProtocol,
    nodeOwner: Identity,
    adapters: GroupHostAdapters
) async throws -> GroupEntityHost {
    try await GroupEntityHost(
        testingResolver: resolver,
        identityVault: identityVault,
        nodeOwner: nodeOwner,
        adapters: adapters,
        clock: { Date.distantFuture },
        heartbeatInterval: 1
    )
}
#endif
