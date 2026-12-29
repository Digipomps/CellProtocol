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
        let scopes: Set<BridgeIdentityProofScope>
        let expiresAt: Date?
        let monotonicDeadline: TimeInterval?
    }

    private let lock = NSLock()
    private let principal: Identity
    private let vault: IdentityVaultProtocol?
    private let pinnedScopes: Set<BridgeIdentityProofScope>?
    private var discoveredScope: BridgeIdentityProofScope?
    /// Cold lookup of the requester's own named identity-unique Cell: the peer
    /// needs an origin proof before it answers the first description. The only
    /// proof given before a description is for this locally trusted scope: the
    /// named Cell this bridge itself asked for, in a domain supplied by host
    /// policy. The peer chooses neither. A concrete Cell is accepted as a scope
    /// only after its description names that domain and this bridge's own
    /// signing key as owner. Never used when the host pinned scopes.
    private let ownNamedRequest: BridgeIdentityProofScope?
    /// The domain host policy expects the described concrete Cell to carry. A
    /// generic Cell type can keep its own domain inside a scaffold's domain.
    private let trustedDescribedDomain: String?
    private var bootstrapSpent = false
    private var descriptionRefused = false
    private var leases: [Int: Lease] = [:]
    private var generation: UInt64 = 0

    init(owner: Identity, scopes: [BridgeIdentityProofScope]? = nil, ownNamedRequest: BridgeIdentityProofScope? = nil,
         describedDomain: String? = nil) {
        let request = ownNamedRequest.flatMap { $0.domain.isEmpty || $0.resource.isEmpty ? nil : $0 }
        self.ownNamedRequest = request
        trustedDescribedDomain = request.map { describedDomain.flatMap { $0.isEmpty ? nil : $0 } ?? $0.domain }
        principal = owner.publicIdentitySnapshot()
        vault = owner.identityVault is BridgeIdentityVault ? nil : owner.identityVault
        pinnedScopes = scopes.map(Set.init)
    }

    /// `owner` is the owner named by the peer's description, if any.
    func discovered(domain: String, resource: String, owner: Identity? = nil) {
        let described = BridgeIdentityProofScope(domain: domain, resource: resource)
        var refusal: String?
        lock.withLock {
            guard !descriptionRefused else { return }
            if ownNamedRequest != nil {
                // Bind this request to exactly its own Cell before any concrete proof.
                if described.domain != trustedDescribedDomain { refusal = "description_domain_not_trusted" }
                else if owner == nil { refusal = "description_owner_missing" }
                else if owner?.referencesSameSigningIdentity(as: principal) != true { refusal = "description_owner_key_mismatch" }
                if refusal != nil {
                    // Fail closed: this bridge generation gives no further proofs.
                    descriptionRefused = true
                    discoveredScope = nil
                    leases.removeAll()
                    return
                }
            }
            discoveredScope = described
        }
        if let refusal {
            CellBase.diagnosticLog("Identity proof description refused code=\(refusal)", domain: .bridge)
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
        case .description, .admit, .agreement, .contract, .revocation, .feed, .get, .set, .connectEmitter,
             .absorbFlow, .removeConnecion, .dropFlow, .disconnectAll, .unsubscribeAll:
            break
        default:
            return
        }
        lock.withLock {
            purgeExpired(now: now, monotonic: monotonic)
            guard !descriptionRefused else {
                CellBase.diagnosticLog("Identity proof lease skipped code=description_refused cid=\(command.cid)", domain: .bridge)
                return
            }
            var scopes = pinnedScopes ?? Set(discoveredScope.map { [$0] } ?? [])
            if pinnedScopes == nil, let ownNamedRequest {
                if discoveredScope != nil {
                    // The peer resolves the caller's named Cell again inside later
                    // operations. Keep answering for that one trusted name.
                    scopes.insert(ownNamedRequest)
                } else if command.command == .description, !bootstrapSpent {
                    // Before any description: only this bridge's own named request.
                    bootstrapSpent = true
                    scopes = [ownNamedRequest]
                }
            }
            guard !scopes.isEmpty else {
                CellBase.diagnosticLog("Identity proof lease skipped code=no_scopes cid=\(command.cid)", domain: .bridge)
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
                    : scope.resource == ownNamedRequest?.resource ? "own_named_request_in_other_domain"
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
            bootstrapSpent = false
            descriptionRefused = false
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
