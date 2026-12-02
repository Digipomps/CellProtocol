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
