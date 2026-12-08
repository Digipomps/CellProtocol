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
    /// One instance per entity (PDD identitet-og-entitet-retting AP 4.1).
    /// The instance is keyed on the entity's owner identity. It opens for
    /// that owner, or for an identity with a verified `same_entity` link to
    /// the owner for the cell's domain that also proves its own key.
    /// `identityUnique` keeps meaning one instance per identity: a link never
    /// opens an identity-unique cell.
    case entityUnique
    case identityUnique
}

extension CellUsageScope {
    /// Scopes whose instances belong to an owner and are never shared by name.
    public var isOwnerBound: Bool { self == .identityUnique || self == .entityUnique }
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

class CellResolve {
    let name: String
    let cellType: OwnerInstantiable.Type
    let cellScope: CellUsageScope
    let identityDomain: String
    let cellPersistancy: Persistancy
    let lifecyclePolicy: CellLifecyclePolicy?
    let resolver: CellResolver

    /// The Identity the current vault already holds for `identityDomain`, or
    /// nil. Never creates one: provisioning identities is the host's decision.
    func existingDomainIdentity() async -> Identity? {
        await CellBase.defaultIdentityVault?.identity(for: identityDomain, makeNewIfNotFound: false)
    }

    /// Owner of a shared Cell that is about to be created for the first time.
    /// It has no meaning for a Cell that already exists: that Cell's own
    /// `owner` is ground truth.
    func ownerForNewSharedCell() async throws -> Identity {
        guard let identity = await existingDomainIdentity() else {
            CellBase.diagnosticLog(
                "Refusing to create shared Cell \(name): the vault has no identity for domain \(identityDomain). The host must provision it explicitly.",
                domain: .resolver
            )
            throw IdentityVaultError.noVaultIdentity
        }
        return identity
    }

    func new(requester: Identity) async throws -> OwnerInstantiable {
        return await cellType.init(owner: requester) // Maybe a bit dirty but it should always return from vault
    }
    init (name: String, cellType: OwnerInstantiable.Type, cellScope: CellUsageScope = .template, percistancy: Persistancy = .ephemeral, lifecyclePolicy: CellLifecyclePolicy? = nil, identityDomain: String, resolver: CellResolver) async throws {
        self.name = name
        self.cellType = cellType
        self.cellScope = cellScope
        self.identityDomain = identityDomain
        self.resolver = resolver
        self.cellPersistancy = percistancy // TODO: needs better encoding
        self.lifecyclePolicy = lifecyclePolicy
    }

}
