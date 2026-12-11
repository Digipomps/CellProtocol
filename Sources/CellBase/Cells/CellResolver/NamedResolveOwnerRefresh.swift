// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Coalesces concurrent bootstrap requests without treating a failed lookup as
/// completion. A late result from an old vault must never overwrite new owners.
actor NamedResolveOwnerRefresh {
    private struct Version: Equatable {
        let vault: UInt64
        let resolves: UInt64
    }
    private var completed: Version?
    private var pending: (id: UUID, version: Version, task: Task<Bool, Never>)?

    func refresh(auditor: ResolverAuditor, onlyIfNeeded: Bool) async {
        var generation: UInt64
        repeat {
            generation = CellBase.identityVaultGeneration
            await refreshOnce(auditor: auditor, onlyIfNeeded: onlyIfNeeded)
        } while !Task.isCancelled && generation != CellBase.identityVaultGeneration
    }

    private func refreshOnce(auditor: ResolverAuditor, onlyIfNeeded: Bool) async {
        let snapshot = CellBase.identityVaultSnapshot
        guard let vault = snapshot.vault else { return }
        let registrations = await auditor.namedResolvesSnapshot()
        guard CellBase.identityVaultGeneration == snapshot.generation else { return }
        let version = Version(vault: snapshot.generation, resolves: registrations.revision)
        if let completed, completed.vault == version.vault, completed.resolves > version.resolves { return }
        if let pending, pending.version.vault == version.vault, pending.version.resolves > version.resolves {
            _ = await pending.task.value
            return
        }
        if onlyIfNeeded, completed == version { return }
        if let pending, pending.version == version {
            _ = await pending.task.value
            return
        }

        let id = UUID()
        let task = Task<Bool, Never> {
            let resolves = registrations.resolves
            let domains = Set(resolves.map(\.identityDomain))
            var owners: [String: Identity] = [:]
            for domain in domains.sorted() {
                guard CellBase.identityVaultGeneration == snapshot.generation else { return false }
                if let identity = await vault.identity(for: domain, makeNewIfNotFound: true) {
                    owners[domain] = identity
                }
            }
            // There is no await between the generation check and publication.
            guard self.pending?.id == id else { return false }
            let previousOwners = resolves.map(\.owner)
            let applied = CellBase.withIdentityVaultGeneration(snapshot.generation) {
                for resolve in resolves {
                    if let owner = owners[resolve.identityDomain] { resolve.owner = owner }
                }
            }
            withExtendedLifetime(previousOwners) {}
            CellBase.diagnosticLog(
                "Named owner refresh: cells=\(resolves.count), domains=\(domains.count), resolved=\(owners.count), applied=\(applied)",
                domain: .identity
            )
            return applied && owners.count == domains.count
        }
        pending = (id, version, task)
        let complete = await task.value
        // A newer generation may have started or completed while we awaited.
        guard pending?.id == id else { return }
        pending = nil
        if complete { completed = version }
    }
}
