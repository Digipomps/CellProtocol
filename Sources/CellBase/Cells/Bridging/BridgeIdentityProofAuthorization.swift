// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// A Cell whose identity-origin challenges a locally initiated bridge operation
/// may answer. Hosts can pin scopes before discovery, including known child Cells.
public struct BridgeIdentityProofScope: Hashable, Sendable {
    public let domain: String
    public let resource: String

    public init(domain: String, resource: String) {
        self.domain = domain
        self.resource = resource
    }
}

/// Process-local authority. No field from an incoming command can create a lease.
final class BridgeIdentityProofAuthorization {
    struct Permit {
        let identity: Identity
        let vault: IdentityVaultProtocol
        let generation: UInt64
        let commandID: Int
        let scope: BridgeIdentityProofScope
    }

    private struct Lease {
        var scopes: Set<BridgeIdentityProofScope>
        /// First-description lease that has not yet been bound to a scope.
        var awaitsBootstrapScope = false
        let expiresAt: Date?
        let monotonicDeadline: TimeInterval?
    }

    private let lock = NSLock()
    private let principal: Identity
    private let vault: IdentityVaultProtocol?
    private let pinnedScopes: Set<BridgeIdentityProofScope>?
    private var discoveredScope: BridgeIdentityProofScope?
    /// Cold lookup of an identity-unique Cell: the peer needs an origin proof
    /// before it will answer the first description, so no scope has been
    /// discovered yet. This bridge's own first description may then answer for
    /// (a) the named Cell this bridge itself asked for, which the peer checks
    /// before it creates the requester's instance, and (b) exactly one concrete
    /// scope, fixed by the first such challenge. The description must name
    /// scope (b) exactly and the domain of (a). That yields one peer-named
    /// scope per bridge, as ordinary discovery does, plus the caller's own
    /// request; it is never used when the host pinned scopes.
    private let bootstrapResource: String?
    private var bootstrapNamedDomain: String?
    private var bootstrapScope: BridgeIdentityProofScope?
    private var bootstrapSpent = false
    private var bootstrapViolated = false
    private var leases: [Int: Lease] = [:]
    private var generation: UInt64 = 0

    init(owner: Identity, scopes: [BridgeIdentityProofScope]? = nil, bootstrapResource: String? = nil) {
        let trimmed = bootstrapResource?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.bootstrapResource = trimmed.isEmpty ? nil : trimmed
        principal = owner.publicIdentitySnapshot()
        vault = owner.identityVault is BridgeIdentityVault ? nil : owner.identityVault
        pinnedScopes = scopes.map(Set.init)
    }

    func discovered(domain: String, resource: String) {
        let described = BridgeIdentityProofScope(domain: domain, resource: resource)
        var mismatchCode = "description_scope_mismatch"
        let mismatch = lock.withLock { () -> Bool in
            let exactDiffers = bootstrapScope.map { $0 != described } ?? false
            let namedDomainDiffers = bootstrapNamedDomain.map { $0 != described.domain } ?? false
            if exactDiffers || namedDomainDiffers {
                mismatchCode = namedDomainDiffers ? "description_domain_differs_from_named_proof"
                    : bootstrapScope?.domain != described.domain
                    ? (bootstrapScope?.resource != described.resource ? "description_domain_and_resource_differ" : "description_domain_differs")
                    : "description_resource_differs"
                // The peer obtained a proof for one scope and described another.
                // Fail closed: this bridge generation gives no further proofs.
                bootstrapViolated = true
                discoveredScope = nil
                leases.removeAll()
                return true
            }
            guard !bootstrapViolated else { return false }
            discoveredScope = described
            return false
        }
        if mismatch {
            CellBase.diagnosticLog("Identity proof bootstrap rejected code=\(mismatchCode)", domain: .bridge)
        }
    }

    func begin(_ command: BridgeCommand, now: Date = Date(), monotonic: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        guard let identity = command.identity,
              identity.referencesSameSigningIdentity(as: principal),
              identity.identityVault != nil,
              !(identity.identityVault is BridgeIdentityVault),
              vault != nil else {
            // Static codes only: no identity, scope or challenge data is logged.
            let code = command.identity == nil ? "no_identity"
                : command.identity?.referencesSameSigningIdentity(as: principal) != true ? "not_principal"
                : command.identity?.identityVault == nil ? "identity_without_vault"
                : command.identity?.identityVault is BridgeIdentityVault ? "identity_vault_is_bridge" : "bridge_owner_without_vault"
            CellBase.diagnosticLog("Identity proof lease skipped code=\(code) cid=\(command.cid)", domain: .bridge)
            return
        }
        switch command.command {
        case .description, .admit, .agreement, .feed, .get, .set, .connectEmitter,
             .absorbFlow, .removeConnecion, .dropFlow, .disconnectAll, .unsubscribeAll:
            break
        default:
            return
        }
        lock.withLock {
            purgeExpired(now: now, monotonic: monotonic)
            var scopes = pinnedScopes ?? Set(discoveredScope.map { [$0] } ?? [])
            if pinnedScopes == nil, let discoveredScope, let bootstrapResource {
                // The peer resolves the caller's named Cell again inside later
                // operations. Keep answering for that one name, in the described
                // domain only: it is the Cell this bridge was opened for.
                scopes.insert(BridgeIdentityProofScope(domain: discoveredScope.domain, resource: bootstrapResource))
            }
            guard !scopes.isEmpty else {
                guard pinnedScopes == nil, command.command == .description,
                      !bootstrapSpent, !bootstrapViolated else {
                    CellBase.diagnosticLog("Identity proof lease skipped code=no_scopes cid=\(command.cid)", domain: .bridge)
                    return
                }
                bootstrapSpent = true
                leases[command.cid] = Lease(scopes: [], awaitsBootstrapScope: true,
                                            expiresAt: now.addingTimeInterval(5), monotonicDeadline: monotonic + 5)
                CellBase.diagnosticLog("Identity proof lease opened cid=\(command.cid) code=first_description_bootstrap", domain: .bridge)
                return
            }
            CellBase.diagnosticLog("Identity proof lease opened cid=\(command.cid) scopes=\(scopes.count) pinned=\(pinnedScopes != nil)", domain: .bridge)
            leases[command.cid] = Lease(
                scopes: scopes,
                expiresAt: command.command == .feed ? nil : now.addingTimeInterval(5),
                monotonicDeadline: command.command == .feed ? nil : monotonic + 5
            )
        }
    }

    func permit(for challenge: IdentitySigningChallenge, identity: Identity, now: Date = Date(), monotonic: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Permit? {
        guard identity.referencesSameSigningIdentity(as: principal), let vault,
              challenge.action == "checkIdentityOrigin", challenge.audience == "GeneralCell" else {
            let code = !identity.referencesSameSigningIdentity(as: principal) ? "not_principal"
                : self.vault == nil ? "bridge_owner_without_vault" : "action_or_audience"
            CellBase.diagnosticLog("Identity proof permit denied code=\(code)", domain: .bridge)
            return nil
        }
        return lock.withLock {
            purgeExpired(now: now, monotonic: monotonic)
            let scope = BridgeIdentityProofScope(domain: challenge.domain, resource: challenge.resource)
            if !bootstrapViolated, let pending = leases.first(where: { $0.value.awaitsBootstrapScope }) {
                if let bootstrapResource, scope.resource == bootstrapResource, bootstrapNamedDomain == nil,
                   bootstrapScope.map({ $0.domain == scope.domain }) ?? true {
                    // The peer proves the requester before creating the named Cell this bridge asked for.
                    bootstrapNamedDomain = scope.domain
                    leases[pending.key]?.scopes.insert(scope)
                    CellBase.diagnosticLog("Identity proof bootstrap bound code=own_named_request cid=\(pending.key)", domain: .bridge)
                } else if bootstrapScope == nil, scope.resource != bootstrapResource,
                          bootstrapNamedDomain.map({ $0 == scope.domain }) ?? true {
                    // Bind the first-description lease to the first concrete scope.
                    bootstrapScope = scope
                    leases[pending.key]?.scopes.insert(scope)
                    CellBase.diagnosticLog("Identity proof bootstrap bound code=first_concrete_scope cid=\(pending.key)", domain: .bridge)
                }
            }
            // Prefer the authority with the longest remaining lifetime. Dictionary
            // order must not bind a streaming proof to a transient operation.
            let lease = leases.filter { $0.value.scopes.contains(scope) }.sorted {
                switch ($0.value.monotonicDeadline, $1.value.monotonicDeadline) {
                case (nil, .some): return true
                case (.some, nil): return false
                case let (.some(lhs), .some(rhs)) where lhs != rhs: return lhs > rhs
                default: break
                }
                if let lhs = $0.value.expiresAt, let rhs = $1.value.expiresAt, lhs != rhs {
                    return lhs > rhs
                }
                return $0.key < $1.key
            }.first
            guard let lease else {
                let sameDomain = leases.values.contains { $0.scopes.contains { $0.domain == scope.domain } }
                let sameResource = leases.values.contains { $0.scopes.contains { $0.resource == scope.resource } }
                let code = leases.isEmpty ? "no_active_lease"
                    : scope.resource == bootstrapResource ? "own_named_request_in_other_domain"
                    : sameResource ? "resource_leased_under_other_domain"
                    : sameDomain ? "domain_leased_for_other_resource" : "scope_not_leased"
                CellBase.diagnosticLog("Identity proof permit denied code=\(code) leases=\(leases.count)", domain: .bridge)
                return nil
            }
            return Permit(identity: principal, vault: vault, generation: generation, commandID: lease.key, scope: scope)
        }
    }

    func complete(_ commandID: Int) { lock.withLock { _ = leases.removeValue(forKey: commandID) } }

    func reset() {
        lock.withLock {
            generation &+= 1
            leases.removeAll()
            discoveredScope = nil
            bootstrapScope = nil
            bootstrapNamedDomain = nil
            bootstrapSpent = false
            bootstrapViolated = false
        }
    }

    func isCurrent(_ permit: Permit, now: Date = Date(), monotonic: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        lock.withLock {
            purgeExpired(now: now, monotonic: monotonic)
            return generation == permit.generation && leases[permit.commandID]?.scopes.contains(permit.scope) == true
        }
    }

    private func purgeExpired(now: Date, monotonic: TimeInterval) {
        leases = leases.filter {
            ($0.value.expiresAt.map { $0 > now } ?? true) &&
            ($0.value.monotonicDeadline.map { $0 > monotonic } ?? true)
        }
    }
}
