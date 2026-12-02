// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  File.swift
//  
//
//  Created by Kjetil Hustveit on 28/11/2022.
//

import Foundation

public enum CellResolveInitMethod : Codable { // 
    case template // Always instantiate new. Instantiate by name, reach instance by uuid
    case singleton // One running, available by name or uuid
    case persistantSingleton
    case personalPersistantSingleton
}

// Should we migrate to this?
public enum CellUsageScope: String {
    case scaffoldUnique
    case template
//        case entityUnique
    case identityUnique
}

extension CellUsageScope: Codable {
    public init(from decoder: Decoder) throws {
        let singleValueContainer = try decoder.singleValueContainer()
        let value = try singleValueContainer.decode(String.self)
        self = try Self(rawValue: value) ?? { throw StringEnumError.decodeError(value) }()
    }
    
    public func encode(to encoder: Encoder) throws {
        var singleValueContainer = encoder.singleValueContainer()
        try singleValueContainer.encode(self.rawValue)
    }
}

public enum Persistancy: String {
    case persistant
    case ephemeral
}

extension Persistancy: Codable {
    public init(from decoder: Decoder) throws {
        let singleValueContainer = try decoder.singleValueContainer()
        let value = try singleValueContainer.decode(String.self)
        self = try Self(rawValue: value) ?? { throw StringEnumError.decodeError(value) }()
    }
    
    public func encode(to encoder: Encoder) throws {
        var singleValueContainer = encoder.singleValueContainer()
        try singleValueContainer.encode(self.rawValue)
    }
}

/// Decides how a named resolve treats its owner identity.
///
/// The policy is stored on the resolve when it is registered and is honoured
/// wherever the resolver would otherwise create an identity, replace the
/// owner, or discard a cell whose owner no longer matches.
public enum CellResolveOwnerPolicy: String, Codable, Sendable {
    /// The owner follows the default identity vault. The identity for the
    /// resolve's identity domain is created when it does not exist, the owner
    /// is replaced by `refreshNamedResolveOwnersFromCurrentVault`, and a
    /// scaffold-unique cell whose owner differs from the resolve owner is
    /// unregistered (and its stored data deleted) so that it is recreated.
    case vaultManaged
    /// The owner is fixed at registration. No identity is ever created, the
    /// owner is never replaced, and an owner mismatch is refused with
    /// `CellResolveOwnerPolicyError.ownerMismatch` instead of unregistering
    /// the cell or deleting stored data.
    ///
    /// The comparison fails closed. A scaffold-unique cell is served only
    /// when its owner has the resolve owner's UUID and signing key
    /// fingerprint; an unreadable owner or a missing key is a mismatch. The
    /// check applies whether the cell is addressed by name or by UUID, and a
    /// stored cell is refused before it is made runtime-ready, registered or
    /// lifecycle-tracked. The owner must therefore carry a signing key.
    case strict
}

public enum CellResolveOwnerPolicyError: Error, Equatable, Sendable {
    /// A strict resolve was registered without an explicit owner and the
    /// vault holds no identity for the identity domain. Nothing was created.
    case ownerIdentityNotFound(identityDomain: String)
    /// A strict resolve was registered with an owner that carries no public
    /// signing key, so no cell could ever be matched to it. Nothing was
    /// registered.
    case ownerSigningKeyMissing(identityDomain: String)
    /// The cell behind a strict resolve is not provably owned by the
    /// resolve owner (UUID and signing key). Nothing was unregistered or
    /// deleted.
    case ownerMismatch(endpoint: String)
}

class CellResolve {
    let name: String
    let cellType: OwnerInstantiable.Type
    let cellScope: CellUsageScope
    let identityDomain: String
    let cellPersistancy: Persistancy
    let lifecyclePolicy: CellLifecyclePolicy?
    let resolver: CellResolver
    let ownerPolicy: CellResolveOwnerPolicy
    private(set) var owner: Identity

    func new() async throws -> OwnerInstantiable {
        return await cellType.init(owner: owner) // Maybe a bit dirty but it should always return from vault
    }
    func new(requester: Identity) async throws -> OwnerInstantiable {
        return await cellType.init(owner: requester) // Maybe a bit dirty but it should always return from vault
    }

    /// Resolves the owner from `CellBase.defaultIdentityVault` by identity
    /// domain. Under `.vaultManaged` a missing identity is created; under
    /// `.strict` it is not, and registration fails instead.
    init (name: String, cellType: OwnerInstantiable.Type, cellScope: CellUsageScope = .template, percistancy: Persistancy = .ephemeral, lifecyclePolicy: CellLifecyclePolicy? = nil, identityDomain: String, ownerPolicy: CellResolveOwnerPolicy = .vaultManaged, resolver: CellResolver) async throws {
        self.name = name
        self.cellType = cellType
        self.cellScope = cellScope
        self.identityDomain = identityDomain
        self.resolver = resolver
        self.ownerPolicy = ownerPolicy

        switch ownerPolicy {
        case .vaultManaged:
            guard let tmpOwner = await (CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: true)) else {
                throw IdentityVaultError.noVaultIdentity
            }
            self.owner = tmpOwner
        case .strict:
            guard let existingOwner = await (CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: false)) else {
                throw CellResolveOwnerPolicyError.ownerIdentityNotFound(identityDomain: identityDomain)
            }
            self.owner = existingOwner
        }

        self.cellPersistancy = percistancy // TODO: needs better encoding
        self.lifecyclePolicy = lifecyclePolicy
    }

    /// Takes the owner explicitly. Does not read `CellBase.defaultIdentityVault`
    /// and never creates an identity, whatever the policy.
    init(name: String, cellType: OwnerInstantiable.Type, cellScope: CellUsageScope = .template, percistancy: Persistancy = .ephemeral, lifecyclePolicy: CellLifecyclePolicy? = nil, identityDomain: String, owner: Identity, ownerPolicy: CellResolveOwnerPolicy, resolver: CellResolver) {
        self.name = name
        self.cellType = cellType
        self.cellScope = cellScope
        self.identityDomain = identityDomain
        self.resolver = resolver
        self.ownerPolicy = ownerPolicy
        self.owner = owner
        self.cellPersistancy = percistancy
        self.lifecyclePolicy = lifecyclePolicy
    }

    /// Replaces the owner with the vault's current identity for the identity
    /// domain. A strict resolve keeps its owner and returns `false`.
    @discardableResult
    func replaceOwnerFromVault(_ identity: Identity) -> Bool {
        guard ownerPolicy != .strict else { return false }
        owner = identity
        return true
    }

}
