// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// What the node directory asks of its host: groups declared at runtime, a
// genesis window opened by the node owner, a group listed as trusted for one
// consumer context, the groups one person is part of, a founder's receipt
// held against the ledger, and groups created from a surface.
//
// Every act that writes is the node owner's, or an admitted creator's under
// the creation policy, and every one goes through the node ledger first. The
// two places an identity is ever made are here, on an explicit act:
// `prepareDeclared` for the node owner, and `prepareCreation` for an
// admitted creator whose host allows creation. Start and restore make none.
//
// Founding a group grants nobody trust in it. Trust is listed per consumer
// context by the node owner, in the node's TrustedIssuers, and nothing here
// lists it on its own.

/// Why the directory did not do what it was asked. The code is fixed text
/// and carries nothing from storage or from the caller.
public struct GroupDirectoryError: Error, Equatable, Sendable {
    public let reasonCode: String

    public init(_ reasonCode: String) {
        self.reasonCode = reasonCode
    }

    public init(_ refusal: GroupEntityRefusal) {
        self.reasonCode = refusal.rawValue
    }

    public static let invalidPayload = GroupDirectoryError("invalid_payload")
    /// The slug starts with the prefix only groups created from a surface use.
    public static let slugReserved = GroupDirectoryError("slug_reserved")
    /// The anchor, or one of the cell names it gives, is held already.
    public static let slugTaken = GroupDirectoryError("slug_taken")
    public static let invalidDefinition = GroupDirectoryError("invalid_definition")
    public static let nodeOwnerRequired = GroupDirectoryError("node_owner_required")
    public static let notBound = GroupDirectoryError("directory_not_bound")
    /// The group already has cells, so no genesis window opens for it.
    public static let cellsAlreadyRecorded = GroupDirectoryError("cells_already_recorded")
    public static let alreadyActive = GroupDirectoryError("already_active")
    public static let reservationOpen = GroupDirectoryError("reservation_open")
    public static let reservationNotFound = GroupDirectoryError("reservation_not_found")
    public static let reservationExpired = GroupDirectoryError("reservation_expired")
    public static let sealHashDiffers = GroupDirectoryError("seal_hash_differs")
    public static let freshAuthFailed = GroupDirectoryError("fresh_auth_failed")
    public static let trustedIssuersUnavailable = GroupDirectoryError("trusted_issuers_unavailable")
    public static let trustedIssuersRefused = GroupDirectoryError("trusted_issuers_refused")
    /// The consumer context holds another policy than the one asked for, or
    /// lists another issuer.
    public static let trustContextConflict = GroupDirectoryError("trust_context_conflict")
    /// TrustedIssuers holds the group's issuer as suspended or revoked.
    public static let trustedIssuerNotActive = GroupDirectoryError("trusted_issuer_not_active")
    /// A listing for the role claim names a value that is no role id of the
    /// group's catalogue, such as a label.
    public static let trustRoleUnknown = GroupDirectoryError("trust_role_unknown")
}

/// What a node owner states to declare a group at runtime. The host fills in
/// the rest: the group's two keys, made by custody, the seal time, the cell
/// names, the purpose prefix and the custody requirement.
public struct GroupDeclarationRequest: Equatable, Sendable {
    /// The anchor is `entity:<slug>`. A slug may not start with `g-`, which
    /// is kept for groups created from a surface.
    public var slug: String
    public var displayName: String
    public var ownershipTemplateID: String
    public var founders: [IdentityPublicKeyDescriptor]
    public var credentialType: String
    public var timeZoneID: String
    public var initialRoles: GroupRoleCatalogue
    public var messages: GroupMessageTable

    public init(
        slug: String,
        displayName: String,
        ownershipTemplateID: String,
        founders: [IdentityPublicKeyDescriptor],
        credentialType: String = GroupDeclarationRequest.defaultCredentialType,
        timeZoneID: String = "UTC",
        initialRoles: GroupRoleCatalogue = .open,
        messages: GroupMessageTable = .neutralEnglish
    ) {
        self.slug = slug
        self.displayName = displayName
        self.ownershipTemplateID = ownershipTemplateID
        self.founders = founders
        self.credentialType = credentialType
        self.timeZoneID = timeZoneID
        self.initialRoles = initialRoles
        self.messages = messages
    }

    public static let defaultCredentialType = "GroupRoleCredential"

    /// The purpose prefix a runtime group gets: `purpose://group.<slug>.`.
    public static func purposePrefix(for anchor: GroupAnchor) -> String {
        "purpose://group.\(anchor.slug)."
    }
}

/// One consumer context a group is listed as trusted for: the TrustedIssuers
/// policy of that context, and the group's issuer allowed in it.
public struct GroupTrustContext: Equatable, Sendable {
    public let contextID: String
    /// Where in the credential the claim is read, such as
    /// `credentialSubject.role`.
    public let claimPath: String
    /// What the claim must equal.
    public let expectedValue: String
    public let requireRevocationCheck: Bool
    /// The oldest credential the context accepts.
    public let maximumCredentialAgeSeconds: Double

    public init(
        contextID: String,
        claimPath: String,
        expectedValue: String,
        requireRevocationCheck: Bool = true,
        maximumCredentialAgeSeconds: Double = 366 * 24 * 60 * 60
    ) {
        self.contextID = contextID
        self.claimPath = claimPath
        self.expectedValue = expectedValue
        self.requireRevocationCheck = requireRevocationCheck
        self.maximumCredentialAgeSeconds = maximumCredentialAgeSeconds
    }
}

/// What listing a group for one context did.
public struct GroupTrustListing: Equatable, Sendable {
    public let anchor: GroupAnchor
    public let issuerDID: String
    public let contextID: String
    /// False when the context held this very policy already.
    public let policyWritten: Bool
}

/// The challenge a creator's passkey answers to confirm a creation: it binds
/// the anchor, the seal the creator founds, the creator and a nonce the
/// directory issued for that one answer.
public enum GroupCreationChallenge {
    public static let domainSeparator = "haven.group.creation.v1\n"

    public static func challenge(anchorID: String, sealHash: Data, creatorUUID: String, nonce: Data) -> Data {
        var message = Data(domainSeparator.utf8)
        for field in [Data(anchorID.utf8), sealHash, Data(creatorUUID.utf8), nonce] {
            let count = UInt32(truncatingIfNeeded: field.count)
            message.append(contentsOf: [
                UInt8(truncatingIfNeeded: count >> 24),
                UInt8(truncatingIfNeeded: count >> 16),
                UInt8(truncatingIfNeeded: count >> 8),
                UInt8(truncatingIfNeeded: count),
            ])
            message.append(field)
        }
        return Data(SHA256.hash(data: message))
    }
}

/// An outstanding creation challenge.
struct GroupCreationChallengeIssued: Equatable, Sendable {
    let creator: IdentityPublicKeyDescriptor
    let challenge: Data
    let expiresAt: Date
}

/// What `create.prepare` gives the creator.
public struct GroupCreationPrepared: Equatable, Sendable {
    public let definition: GroupDefinition
    public let sealHash: Data
    /// What the creator's passkey answers.
    public let challenge: Data
    /// When the reservation runs out.
    public let reservationExpiresAt: String
}

/// One group as a person who is part of it sees it in the directory.
public struct GroupDirectoryRow: Equatable, Sendable {
    public let anchor: GroupAnchor
    public let displayName: String
    public let groupEndpoint: String
    public let vaultEndpoint: String
    /// `ready`, `awaiting_genesis`, `stopped`, `refused` or `reserved`.
    public let status: String
    public let refusal: GroupEntityRefusal?
    public let trustTier: GroupTrustTier
    /// The founder's receipt, once the group is founded.
    public let receipt: GroupFoundingReceipt?
}

extension GroupStatus {
    /// The status as text, without the refusal code.
    public var directoryText: String {
        switch self {
        case .ready: return "ready"
        case .awaitingGenesis: return "awaiting_genesis"
        case .stopped: return "stopped"
        case .refused: return "refused"
        }
    }

    var refusalCode: GroupEntityRefusal? {
        if case .refused(let code) = self { return code }
        return nil
    }
}

extension GroupEntityHost {
    // MARK: The ledger, for the directory

    /// The ledger as the host holds it now, or why it cannot be used.
    func directoryLedger() async throws -> (book: GroupLedgerBook, view: GroupLedgerView) {
        guard let book = openedLedger?.book else {
            throw GroupDirectoryError(.ledgerUnavailable)
        }
        switch await book.recoveredReading() {
        case .verified(let view):
            return (book, view)
        case .invalid:
            throw GroupDirectoryError(.ledgerInvalid)
        case .absent, .unavailable:
            throw GroupDirectoryError(.ledgerUnavailable)
        }
    }

    /// Appends `entry`. A refusal throws its fixed code. A write whose
    /// outcome is not known is read back, and the ledger decides: `landed`
    /// says whether what it holds now has the record.
    @discardableResult
    func appendForDirectory(
        _ entry: GroupLedgerEntry,
        actor: IdentityPublicKeyDescriptor,
        landed: (GroupLedgerView) -> Bool
    ) async throws -> GroupLedgerView {
        let (book, _) = try await directoryLedger()
        do {
            try await book.append(entry, actor: actor, now: context.now)
        } catch GroupLedgerError.refused(let refusal) {
            throw GroupDirectoryError(refusal.rawValue)
        } catch GroupLedgerError.notValid {
            throw GroupDirectoryError(.ledgerInvalid)
        } catch {
            guard case .verified(let after) = await book.recoveredReading(), landed(after) else {
                throw GroupDirectoryError(.ledgerUnavailable)
            }
            return after
        }
        guard case .verified(let after) = await book.reading else {
            throw GroupDirectoryError(.ledgerUnavailable)
        }
        return after
    }

    /// Runs `body` with the start gate held: a directory act never runs
    /// beside a start, and two never run beside each other.
    func withStartGate<T>(_ body: () async throws -> T) async throws -> T {
        await startGate.acquire()
        do {
            let result = try await body()
            await startGate.release()
            return result
        } catch {
            await startGate.release()
            throw error
        }
    }

    /// A window the ledger holds open for `definition`, or the open
    /// reservation of a group created from a surface, put in the group's
    /// entry where its vault reads it. A group the node recorded as founded
    /// gets nothing.
    func applyLedgerWindow(_ definition: GroupDefinition, reading: GroupLedgerReading) {
        guard case .verified(let view) = reading, let group = view.group(definition.anchor),
              group.isActive == false, group.isAbandoned == false,
              let hash = try? definition.definitionHash() else {
            return
        }
        let now = context.now
        var until: Date?
        if let window = group.genesisWindow, window.definitionHash == hash, window.isOpen(now: now) {
            until = GroupDefinition.date(window.expiresAt)
        }
        if let declaration = group.declaration, declaration.kind == .reserved,
           declaration.definitionHash == hash,
           let expiresAt = declaration.expiresAt, let expires = GroupDefinition.date(expiresAt), now < expires {
            until = max(until ?? expires, expires)
        }
        guard let until else { return }
        _ = try? update(definition.anchor) {
            guard $0.genesisRecorded == false else { return }
            $0.genesisOpenUntil = max($0.genesisOpenUntil ?? until, until)
        }
    }

    /// The definition of `anchor`: the one registered, or the one the ledger
    /// holds.
    func knownDefinition(_ anchor: GroupAnchor, view: GroupLedgerView?) -> GroupDefinition? {
        if let entry = entry(for: anchor) { return entry.definition }
        return view?.group(anchor)?.declaration?.definition
    }

    /// Whether a new definition under `anchor` with `displayName` would take
    /// something the node holds: the anchor, its derived cell names, or the
    /// folded display name, or a cell name the host's own name authority
    /// holds or cannot say is free. Nothing is changed.
    private func freshNameFault(
        anchor: GroupAnchor, displayName: String, view: GroupLedgerView
    ) async -> GroupDirectoryError? {
        let names = GroupNames(derivedFrom: anchor)
        if view.group(anchor) != nil || entry(for: anchor) != nil
            || names.foldedNames.contains(where: { resolver.groupTable.holdsCellName($0) }) {
            return .slugTaken
        }
        if await nameAuthorityFault(of: names, cellsRecorded: false) != nil {
            return .slugTaken
        }
        let folded = GroupNameFolding.fold(displayName)
        let ledgerNames = view.groups.compactMap { $0.declaration?.definition?.foldedDisplayName }
        let tableNames = resolver.groupTable.anchors.compactMap { entry(for: $0)?.definition.foldedDisplayName }
        if (ledgerNames + tableNames).contains(folded) {
            return GroupDirectoryError(.displayNameTaken)
        }
        return nil
    }

    /// Makes the two keys of a new group through custody. Called only on an
    /// explicit act.
    private func provisionKeys(for anchor: GroupAnchor) async throws -> GroupProvisionedKeys {
        do {
            return try await adapters.custody.provision(for: anchor)
        } catch let error as GroupKeyCustodyError {
            throw GroupDirectoryError(error.rawValue)
        } catch {
            throw GroupDirectoryError(GroupKeyCustodyError.provisionFailed.rawValue)
        }
    }

    /// Two keys that are nobody's, to check a definition with before custody
    /// makes the real ones. They are never stored or used to sign.
    static func standInKeys() -> GroupProvisionedKeys {
        func key() -> IdentityPublicKeyDescriptor {
            var bytes = Data(count: 32)
            for index in bytes.indices { bytes[index] = UInt8.random(in: 0...255) }
            return IdentityPublicKeyDescriptor(
                uuid: UUID().uuidString, publicKey: bytes, algorithm: .EdDSA, curveType: .Curve25519)
        }
        return GroupProvisionedKeys(cellOwnerKey: key(), custodianKey: key())
    }

    private func runtimeDefinition(
        anchor: GroupAnchor,
        displayName: String,
        credentialType: String,
        ownershipTemplateID: String,
        ownerRoleID: String,
        timeZoneID: String,
        initialRoles: GroupRoleCatalogue,
        messages: GroupMessageTable,
        founders: [IdentityPublicKeyDescriptor],
        keys: GroupProvisionedKeys
    ) throws -> GroupDefinition {
        let sealedAt = IdentityLinkProtocolService.iso8601(context.now)
        return try GroupDefinition(validating: GroupDefinition.Draft(
            anchor: anchor,
            displayName: displayName,
            credentialType: credentialType,
            ownershipTemplateID: ownershipTemplateID,
            ownerRoleID: ownerRoleID,
            sealedAt: sealedAt,
            timeZoneID: timeZoneID,
            initialRoles: initialRoles,
            purposePrefix: GroupDeclarationRequest.purposePrefix(for: anchor),
            founders: founders,
            custodianKey: keys.custodianKey,
            cellOwnerKey: keys.cellOwnerKey,
            keyCustody: adapters.custody.keysAreExportable ? .softwareTestKeyAllowed : .nonExportableRequired,
            messages: messages,
            trust: .nodeLedger
        ))
    }

    // MARK: Declaring

    /// Makes the two identities of a new group through custody and returns
    /// the finished definition, anchored in the ledger. Nothing is written
    /// to the ledger and nothing is registered: `declare(_:)` does that, and
    /// the definition's canonical file bytes may be put in the start-time
    /// files to pin it from the next start.
    ///
    /// Throws `GroupDirectoryError`. A slug that is taken, or a display name
    /// another group folds to, is refused before any key is made.
    public func prepareDeclared(_ request: GroupDeclarationRequest) async throws -> GroupDefinition {
        try await withStartGate {
            guard let anchor = try? GroupAnchor(slug: request.slug) else {
                throw GroupDirectoryError.invalidPayload
            }
            guard anchor.isRuntimeCreated == false else {
                throw GroupDirectoryError.slugReserved
            }
            let (_, view) = try await directoryLedger()
            if let fault = await freshNameFault(anchor: anchor, displayName: request.displayName, view: view) {
                throw fault
            }
            // The owner role is an id that means nothing, made once here
            // and kept in the definition.
            let ownerRoleID = GroupIdentifier.random()
            func definition(_ keys: GroupProvisionedKeys) throws -> GroupDefinition {
                try runtimeDefinition(
                    anchor: anchor, displayName: request.displayName, credentialType: request.credentialType,
                    ownershipTemplateID: request.ownershipTemplateID, ownerRoleID: ownerRoleID,
                    timeZoneID: request.timeZoneID,
                    initialRoles: request.initialRoles, messages: request.messages,
                    founders: request.founders, keys: keys)
            }
            // The whole definition is checked before any key is made, with
            // stand-in keys: one that will not validate makes none, so a
            // mistyped field never takes the slug.
            guard request.founders.isEmpty == false, (try? definition(Self.standInKeys())) != nil else {
                throw GroupDirectoryError.invalidDefinition
            }
            let keys = try await provisionKeys(for: anchor)
            do {
                return try definition(keys)
            } catch {
                try? await adapters.custody.discard(for: anchor)
                throw GroupDirectoryError.invalidDefinition
            }
        }
    }

    /// Declares `definition` in the node ledger, opens its genesis window for
    /// the fixed 24 hours, registers the group and builds its cells. Nothing
    /// restarts. The founders found it through the group cell.
    ///
    /// Declaring the same definition again returns how the group stands.
    /// Anything else answers `.refused` with a fixed code, and nothing is
    /// written when the identities are missing or another group holds a
    /// name, a key or the display name.
    public func declare(_ definition: GroupDefinition) async -> GroupStatus {
        do {
            return try await declareThrowing(definition)
        } catch let error as GroupDirectoryError {
            return .refused(GroupEntityRefusal(rawValue: error.reasonCode) ?? .definitionConflict)
        } catch {
            return .refused(.definitionConflict)
        }
    }

    /// `declare(_:)`, throwing the directory's code.
    func declareThrowing(_ definition: GroupDefinition) async throws -> GroupStatus {
        try await withStartGate {
            guard definition.trust == .nodeLedger, definition.anchor.isRuntimeCreated == false,
                  let hash = try? definition.definitionHash() else {
                throw GroupDirectoryError(.definitionConflict)
            }
            let (_, view) = try await directoryLedger()
            if let held = view.group(definition.anchor) {
                guard held.isAbandoned == false, let declaration = held.declaration,
                      declaration.kind == .declared, declaration.definitionHash == hash else {
                    throw GroupDirectoryError(.definitionConflict)
                }
                // Declared before: the group is registered as the ledger says.
                if entry(for: definition.anchor) == nil {
                    try await startDeclared(definition)
                }
                return await status(of: definition.anchor) ?? .refused(.notRegistered)
            }
            if let fault = await configurationFault(of: definition) {
                throw GroupDirectoryError(fault)
            }
            if let fault = await nameAuthorityFault(of: definition.names, cellsRecorded: false) {
                throw GroupDirectoryError(fault)
            }
            try await appendForDirectory(.declared(definition), actor: nodeOwnerKey) {
                $0.group(definition.anchor)?.declaration?.definitionHash == hash
            }
            try await appendForDirectory(.genesisOpened(for: definition), actor: nodeOwnerKey) {
                $0.group(definition.anchor)?.genesisWindow?.definitionHash == hash
            }
            try await startDeclared(definition)
            return await status(of: definition.anchor) ?? .refused(.notRegistered)
        }
    }

    /// Registers a group the ledger holds and starts it as a start would.
    private func startDeclared(_ definition: GroupDefinition) async throws {
        let (book, _) = try await directoryLedger()
        try? resolver.groupTable.protect(definition.names, for: definition.anchor, by: attachment)
        let reading = await book.reading
        do {
            try await startGroup(definition, reading: reading, ledgerRefusal: nil, configuredStop: nil)
        } catch let refused as GroupEntityRefused {
            if entry(for: definition.anchor) != nil {
                _ = try? refuse(definition.anchor, refused.code)
            } else {
                throw GroupDirectoryError(refused.code)
            }
        }
    }

    // MARK: Genesis window

    /// Opens a genesis window for a group that has no cells yet, for the
    /// fixed 24 hours, as a ledger record, and builds its cells. A group whose
    /// cells are recorded gets no new window.
    public func openGenesis(for anchor: GroupAnchor) async throws {
        try await withStartGate {
            let (_, view) = try await directoryLedger()
            guard let definition = knownDefinition(anchor, view: view) else {
                throw GroupDirectoryError(.notRegistered)
            }
            let held = view.group(anchor)
            if held?.isActive == true || entry(for: anchor)?.state.genesisRecorded == true {
                throw GroupDirectoryError.alreadyActive
            }
            if held?.cells != nil || entry(for: anchor)?.state.vaultCellUUID != nil {
                throw GroupDirectoryError.cellsAlreadyRecorded
            }
            let hash = try definition.definitionHash()
            try await appendForDirectory(.genesisOpened(for: definition), actor: nodeOwnerKey) {
                $0.group(anchor)?.genesisWindow?.definitionHash == hash
            }
            if entry(for: anchor) == nil {
                try await startDeclared(definition)
                return
            }
            let (book, _) = try await directoryLedger()
            let reading = await book.reading
            applyLedgerWindow(definition, reading: reading)
            guard entry(for: anchor)?.state.refusal == nil else { return }
            if case .genesis = GroupStartPlan(definition: definition, ledger: reading, now: context.now).step {
                try await foundCells(definition)
            }
        }
    }

    // MARK: Trust

    /// Lists `anchor`'s issuer as trusted for one consumer context, in the
    /// node's TrustedIssuers: the context's policy (`policy.upsert`) and the
    /// issuer allowed in it (`issuer.addContext`, or `issuer.upsert` for an
    /// issuer the node has never listed). Other contexts the issuer is
    /// listed for stay as they are.
    ///
    /// Refused, with nothing written (`trust_context_conflict`): a context
    /// that holds any other policy than the one this listing states, in any
    /// field but its display name, and a context that lists another issuer.
    /// One context names one group: the group's issuer is its own custodian
    /// key, so the issuer a context admits binds the anchor too. An issuer
    /// TrustedIssuers holds as suspended or revoked is refused
    /// (`trusted_issuer_not_active`): listing it would grant nothing.
    ///
    /// Listings run one at a time, beside no other directory act, so two
    /// listings never lose each other's context or policy. The node's
    /// TrustedIssuers cell must be the node owner's.
    @discardableResult
    public func listTrust(for anchor: GroupAnchor, context trust: GroupTrustContext) async throws -> GroupTrustListing {
        try await withStartGate {
            try await listTrustAlone(for: anchor, context: trust)
        }
    }

    /// The policy `trust.list` writes for `trust`, every field stated, so a
    /// stored policy is this one exactly when they agree.
    static func trustPolicy(_ trust: GroupTrustContext, credentialType: String) -> Object {
        [
            "contextId": .string(trust.contextID),
            "displayName": .string(trust.contextID),
            "claimSchema": .object([
                "credentialType": .string(credentialType),
                "subjectPath": .string(trust.claimPath),
                "operator": .string("=="),
                "expectedValue": .string(trust.expectedValue),
            ]),
            "threshold": .float(0.6),
            "requireRevocationCheck": .bool(trust.requireRevocationCheck),
            "requireSubjectBinding": .bool(true),
            "requireIndependentSources": .integer(0),
            "maxGraphDepth": .integer(2),
            "acceptedIssuerKinds": .list([]),
            "acceptedDidMethods": .list([.string("did:key")]),
            "timeDecayHalfLifeDays": .float(180),
            "maximumCredentialAgeSeconds": .float(trust.maximumCredentialAgeSeconds),
            "status": .string("active"),
        ]
    }

    private func listTrustAlone(for anchor: GroupAnchor, context trust: GroupTrustContext) async throws -> GroupTrustListing {
        let view = try? await directoryLedger().view
        guard let definition = knownDefinition(anchor, view: view) else {
            throw GroupDirectoryError(.notRegistered)
        }
        guard trust.contextID.isEmpty == false, trust.claimPath.isEmpty == false,
              trust.maximumCredentialAgeSeconds.isFinite, trust.maximumCredentialAgeSeconds > 0 else {
            throw GroupDirectoryError.invalidPayload
        }
        // A listing for the role claim names a role by its id in the
        // group's catalogue, never by a word or a label: the node owner
        // never types the role.
        if trust.claimPath == Self.roleClaimPath {
            let catalogue = await catalogueInForce(anchor, definition: definition)
            guard catalogue.allows(trust.expectedValue) else {
                throw GroupDirectoryError.trustRoleUnknown
            }
        }
        guard let issuerDID = try? IdentityLinkProtocolService.did(for: definition.custodianKey) else {
            throw GroupDirectoryError.trustedIssuersUnavailable
        }
        let issuers = try await trustedIssuers()
        let owner = nodeOwner

        // Everything is read and checked before anything is written.
        func objects(_ keypath: String) async throws -> [Object] {
            guard case .list(let held)? = try? await issuers.get(keypath: keypath, requester: owner) else {
                throw GroupDirectoryError.trustedIssuersRefused
            }
            return held.compactMap { if case .object(let object) = $0 { return object } else { return nil } }
        }
        let listedIssuers = try await objects("trustedIssuers.issuers")
        let ownProfile = listedIssuers.first { $0["issuerId"] == .string(issuerDID) }
        if let ownProfile, ownProfile["status"] != .string("active") {
            throw GroupDirectoryError.trustedIssuerNotActive
        }
        let others = listedIssuers.filter { profile in
            guard profile["issuerId"] != .string(issuerDID), case .list(let contexts)? = profile["contexts"] else {
                return false
            }
            return contexts.contains(.string(trust.contextID))
        }
        guard others.isEmpty else {
            throw GroupDirectoryError.trustContextConflict
        }
        let policy = Self.trustPolicy(trust, credentialType: definition.credentialType)
        let existing = try await objects("trustedIssuers.policies").first { $0["contextId"] == .string(trust.contextID) }
        var policyWritten = false
        if let existing {
            // Kept only when it is this very policy, in every field it states.
            var held = existing
            var stated = policy
            held["displayName"] = nil
            stated["displayName"] = nil
            guard held == stated else {
                throw GroupDirectoryError.trustContextConflict
            }
        } else {
            let written = try? await issuers.set(
                keypath: "trustedIssuers.policy.upsert", value: .object(policy), requester: owner)
            guard case .object(let stored)? = written, stored["contextId"] == .string(trust.contextID) else {
                throw GroupDirectoryError.trustedIssuersRefused
            }
            policyWritten = true
        }

        // The issuer in the context. `addContext` merges; only an issuer the
        // node has never listed is made, with this one context.
        let addition: Object = ["issuerId": .string(issuerDID), "contextId": .string(trust.contextID)]
        let added: ValueType?
        if ownProfile != nil {
            added = try? await issuers.set(
                keypath: "trustedIssuers.issuer.addContext", value: .object(addition), requester: owner)
        } else {
            let profile: Object = [
                "issuerId": .string(issuerDID),
                "displayName": .string(definition.displayName),
                "issuerKind": .string("organization"),
                "baseWeight": .float(1.0),
                "contexts": .list([.string(trust.contextID)]),
                "status": .string("active"),
            ]
            added = try? await issuers.set(
                keypath: "trustedIssuers.issuer.upsert", value: .object(profile), requester: owner)
        }
        guard case .object(let profile)? = added, case .list(let contexts)? = profile["contexts"],
              contexts.contains(.string(trust.contextID)), profile["status"] == .string("active") else {
            throw GroupDirectoryError.trustedIssuersRefused
        }
        return GroupTrustListing(
            anchor: anchor, issuerDID: issuerDID, contextID: trust.contextID, policyWritten: policyWritten)
    }

    /// Where a group's role credential carries the role.
    static let roleClaimPath = "credentialSubject." + OrganizationRoleCredential.Field.role

    /// The role catalogue in force for `anchor`: the live group cell's, or
    /// the definition's while no group cell runs.
    private func catalogueInForce(_ anchor: GroupAnchor, definition: GroupDefinition) async -> GroupRoleCatalogue {
        if let uuid = entry(for: anchor)?.state.groupCellUUID,
           let group = await resolver.liveNamedCell(named: definition.names.group) as? GroupEntityCell,
           group.uuid == uuid,
           let catalogue = await group.catalogueInForce() {
            return catalogue
        }
        return definition.initialRoles
    }

    /// The node's TrustedIssuers, at the endpoint relying conditions read,
    /// when it is the node owner's.
    private func trustedIssuers() async throws -> TrustedIssuerCell {
        guard let found = try? await resolver.cellAtEndpoint(
                endpoint: TrustedIssuerEvaluationReceipt.verifierEndpoint, requester: nodeOwner),
              let cell = found as? TrustedIssuerCell,
              let owner = try? IdentityLinkProtocolService.descriptor(for: cell.storedOwnerIdentity),
              GroupKeyMaterial.same(owner, nodeOwnerKey) else {
            throw GroupDirectoryError.trustedIssuersUnavailable
        }
        return cell
    }

    // MARK: Reading

    /// The groups `presented` is part of: a founder or an owner of, or the
    /// creator of. Nothing about any other group.
    func groups(of presented: IdentityPublicKeyDescriptor) async -> [GroupDirectoryRow] {
        let view = try? await directoryLedger().view
        var rows: [GroupDirectoryRow] = []
        var seen: Set<GroupAnchor> = []
        for anchor in resolver.groupTable.anchors {
            guard let entry = entry(for: anchor) else { continue }
            let definition = entry.definition
            // The creator of a group made from a surface, and whoever the
            // group cell takes as an owner now: a founder until the group is
            // founded, a member of the policy in force after. Without a live
            // group cell, the definition's founders.
            var member = view?.group(anchor)?.creator.map { GroupKeyMaterial.same($0, presented) } ?? false
            if let uuid = entry.state.groupCellUUID,
               let group = await resolver.liveNamedCell(named: definition.names.group) as? GroupEntityCell,
               group.uuid == uuid {
                let started = await group.startedView()
                member = member || group.isOwner(presented, view: started)
            } else {
                member = member || definition.founders.contains { GroupKeyMaterial.same($0, presented) }
            }
            guard member else { continue }
            seen.insert(anchor)
            let status = await status(of: anchor) ?? .refused(.notRegistered)
            let receipt = status == .ready || status == .stopped ? await foundingReceipt(for: anchor) : nil
            rows.append(GroupDirectoryRow(
                anchor: anchor, displayName: definition.displayName,
                groupEndpoint: definition.names.groupEndpoint, vaultEndpoint: definition.names.vaultEndpoint,
                status: status.directoryText, refusal: status.refusalCode,
                trustTier: adapters.ledgerAnchoring.tier(for: definition.trust), receipt: receipt))
        }
        // Reservations of this creator that have no cells yet.
        for group in view?.groups ?? [] where seen.contains(group.anchor) == false {
            guard let creator = group.creator, GroupKeyMaterial.same(creator, presented),
                  group.isOpenReservation(now: context.now), let definition = group.declaration?.definition else {
                continue
            }
            rows.append(GroupDirectoryRow(
                anchor: group.anchor, displayName: definition.displayName,
                groupEndpoint: definition.names.groupEndpoint, vaultEndpoint: definition.names.vaultEndpoint,
                status: "reserved", refusal: nil, trustTier: adapters.ledgerAnchoring.ledgerTier, receipt: nil))
        }
        return rows
    }

    /// The founder's receipt of a founded group: its seal, its `active`
    /// record and a head the node owner signs over that record now. Any later
    /// head of the same ledger holds the record at the same place, so the
    /// seal, the record and the signed sequence and head hash are the same
    /// whenever it is asked for. The signature bytes need not be: a P-256
    /// key, and Curve25519 on Apple platforms, sign with fresh randomness,
    /// so two receipts of one founding are compared by what they sign.
    func foundingReceipt(for anchor: GroupAnchor) async -> GroupFoundingReceipt? {
        guard let view = try? await directoryLedger().view,
              let record = view.records.first(where: { $0.anchor == anchor && $0.kind == .active }),
              let headHash = try? record.recordHash(),
              let entry = entry(for: anchor), let uuid = entry.state.vaultCellUUID,
              let vault = await resolver.liveNamedCell(named: entry.definition.names.vault) as? OrganizationVaultCell,
              vault.uuid == uuid, let seal = await vault.foundedSeal(),
              let signingData = try? GroupLedgerHead.signingData(
                sequence: record.sequence, headHash: headHash, nodeKey: nodeOwnerKey),
              let signature = try? await nodeOwner.sign(data: signingData), signature.isEmpty == false else {
            return nil
        }
        let receipt = GroupFoundingReceipt(
            seal: seal, record: record,
            head: GroupLedgerHead(sequence: record.sequence, headHash: headHash, nodeKey: nodeOwnerKey, signature: signature))
        return receipt.isIssued(by: nodeOwnerKey) ? receipt : nil
    }

    /// Holds `receipt` against the live ledger.
    func verify(_ receipt: GroupFoundingReceipt) async throws -> GroupReceiptVerdict {
        let (_, view) = try await directoryLedger()
        return view.verdict(on: receipt)
    }

    // MARK: Creating from a surface

    /// Why creation is not open on this host now, or nil.
    func creationFault() -> GroupDirectoryError? {
        if adapters.creation.isClosed { return GroupDirectoryError(.creationClosed) }
        if adapters.custody.durability != .durable { return GroupDirectoryError(.keyStoreNotDurable) }
        if adapters.freshAuth.isAvailable == false { return GroupDirectoryError(RefusingFreshAuthVerifier.refusalCode) }
        return nil
    }

    /// Reserves `entity:g-<slug>` for `creator`, makes the group's keys and
    /// definition, and hands back the seal and a challenge to confirm with.
    /// A creator holds one open reservation; asking again for it gives a new
    /// challenge for the same reservation.
    func prepareCreation(
        displayName: String, slug: String, ownershipTemplateID: String, creator: IdentityPublicKeyDescriptor
    ) async throws -> GroupCreationPrepared {
        if let fault = creationFault() { throw fault }
        return try await withStartGate {
            guard GroupAnchor.isValidSlug(slug), let anchor = try? GroupAnchor(slug: GroupAnchor.runtimeSlugPrefix + slug) else {
                throw GroupDirectoryError.invalidPayload
            }
            await releaseExpiredReservations()
            let (_, view) = try await directoryLedger()
            let now = context.now
            let mine = view.groups.filter { group in
                group.creator.map { GroupKeyMaterial.same($0, creator) } ?? false
            }
            if let open = mine.first(where: { $0.isOpenReservation(now: now) }) {
                guard open.anchor == anchor, let declaration = open.declaration,
                      let definition = declaration.definition, definition.displayName == displayName,
                      let expiresAt = declaration.expiresAt else {
                    throw GroupDirectoryError.reservationOpen
                }
                return try issueCreationChallenge(definition, creator: creator, reservationExpiresAt: expiresAt)
            }
            let held = mine.filter { $0.countsAgainstCreatorLimit(now: now) }.count
            if let refusal = adapters.creation.refusal(forCreatorHolding: held) {
                throw GroupDirectoryError(refusal)
            }
            if let fault = await freshNameFault(anchor: anchor, displayName: displayName, view: view) {
                throw fault
            }
            let ownerRoleID = GroupIdentifier.random()
            func made(_ keys: GroupProvisionedKeys) throws -> GroupDefinition {
                try runtimeDefinition(
                    anchor: anchor, displayName: displayName,
                    credentialType: GroupDeclarationRequest.defaultCredentialType,
                    ownershipTemplateID: ownershipTemplateID, ownerRoleID: ownerRoleID,
                    timeZoneID: "UTC", initialRoles: .open,
                    messages: .neutralEnglish, founders: [creator], keys: keys)
            }
            // Checked whole, with stand-in keys, before any key is made.
            guard (try? made(Self.standInKeys())) != nil else {
                throw GroupDirectoryError.invalidDefinition
            }
            let keys = try await provisionKeys(for: anchor)
            let definition: GroupDefinition
            do {
                definition = try made(keys)
            } catch {
                try? await adapters.custody.discard(for: anchor)
                throw GroupDirectoryError.invalidDefinition
            }
            let hash = try definition.definitionHash()
            let after: GroupLedgerView
            do {
                after = try await appendForDirectory(.reserved(definition), actor: creator) {
                    $0.group(anchor)?.declaration?.definitionHash == hash
                }
            } catch {
                try? await adapters.custody.discard(for: anchor)
                throw error
            }
            guard let expiresAt = after.group(anchor)?.declaration?.expiresAt else {
                throw GroupDirectoryError(.ledgerUnavailable)
            }
            return try issueCreationChallenge(definition, creator: creator, reservationExpiresAt: expiresAt)
        }
    }

    private func issueCreationChallenge(
        _ definition: GroupDefinition, creator: IdentityPublicKeyDescriptor, reservationExpiresAt: String
    ) throws -> GroupCreationPrepared {
        var nonce = Data(count: GroupApprovalChallenge.nonceLength)
        for index in nonce.indices { nonce[index] = UInt8.random(in: 0...255) }
        let sealHash = try definition.expectedSealHash()
        let challenge = GroupCreationChallenge.challenge(
            anchorID: definition.anchor.id, sealHash: sealHash, creatorUUID: creator.uuid, nonce: nonce)
        let reservationEnd = GroupDefinition.date(reservationExpiresAt) ?? context.now
        let expires = min(context.now.addingTimeInterval(GroupApprovalChallenge.maximumAge), reservationEnd)
        locked {
            creationChallenges[definition.anchor] = GroupCreationChallengeIssued(
                creator: creator, challenge: challenge, expiresAt: expires)
        }
        return GroupCreationPrepared(
            definition: definition, sealHash: sealHash, challenge: challenge,
            reservationExpiresAt: reservationExpiresAt)
    }

    /// Takes the outstanding challenge of `anchor` for `creator`, once.
    private func redeemCreationChallenge(
        _ anchor: GroupAnchor, creator: IdentityPublicKeyDescriptor, offered: Data
    ) throws -> Data {
        try locked {
            guard let issued = creationChallenges[anchor], GroupKeyMaterial.same(issued.creator, creator) else {
                throw GroupDirectoryError(GroupApprovalNonceRefusal.missing.rawValue)
            }
            creationChallenges[anchor] = nil
            guard context.now < issued.expiresAt else {
                throw GroupDirectoryError(GroupApprovalNonceRefusal.expired.rawValue)
            }
            guard issued.challenge == offered else {
                throw GroupDirectoryError(GroupApprovalNonceRefusal.challengeMismatch.rawValue)
            }
            return issued.challenge
        }
    }

    /// The creator's reservation of `anchor`, open now, or a refusal.
    private func openReservation(
        _ anchor: GroupAnchor, creator: IdentityPublicKeyDescriptor, view: GroupLedgerView
    ) throws -> (group: GroupLedgerGroup, definition: GroupDefinition) {
        guard let group = view.group(anchor), let declared = group.creator,
              GroupKeyMaterial.same(declared, creator), group.isAbandoned == false,
              let definition = group.declaration?.definition else {
            throw GroupDirectoryError.reservationNotFound
        }
        guard group.cells == nil else { throw GroupDirectoryError.cellsAlreadyRecorded }
        guard group.isOpenReservation(now: context.now) else { throw GroupDirectoryError.reservationExpired }
        return (group, definition)
    }

    /// Confirms a reservation with the creator's fresh authentication:
    /// records the cells, builds them, and founds the group with the creator
    /// as its one founder. Returns the definition of the group.
    func confirmCreation(
        anchor: GroupAnchor, sealHash: Data, evidence: IdentityLinkFreshAuthEvidence, creator: Identity
    ) async throws -> GroupDefinition {
        let definition = try await buildConfirmedCells(
            anchor: anchor, sealHash: sealHash, evidence: evidence, creator: creator)
        // Genesis as any founder founds a group: through the group cell, with
        // the creator's own key. Outside the start gate, as the vault records
        // the founding in the ledger itself.
        try await foundThroughGroupCell(definition, founder: creator)
        return definition
    }

    /// The first half of a confirm: checks the reservation, the seal and the
    /// fresh authentication, records the cells and builds them. A process
    /// that stops after it leaves a group whose cells exist and that is not
    /// founded; `settleIncompleteCreation` deals with it.
    func buildConfirmedCells(
        anchor: GroupAnchor, sealHash: Data, evidence: IdentityLinkFreshAuthEvidence, creator: Identity
    ) async throws -> GroupDefinition {
        if let fault = creationFault() { throw fault }
        guard let presented = try? IdentityLinkProtocolService.descriptor(for: creator) else {
            throw GroupDirectoryError.invalidPayload
        }
        let definition: GroupDefinition = try await withStartGate {
            let (_, view) = try await directoryLedger()
            let (_, definition) = try openReservation(anchor, creator: presented, view: view)
            guard (try? definition.expectedSealHash()) == sealHash else {
                throw GroupDirectoryError.sealHashDiffers
            }
            let challenge = try redeemCreationChallenge(anchor, creator: presented, offered: evidence.challenge)
            guard await adapters.freshAuth.verify(
                evidence: evidence, expectedChallenge: challenge, approver: presented, now: context.now) else {
                throw GroupDirectoryError.freshAuthFailed
            }
            if let fault = await configurationFault(of: definition) {
                throw GroupDirectoryError(fault)
            }
            try? resolver.groupTable.protect(definition.names, for: anchor, by: attachment)
            do {
                let first = try await registerVault(definition, plan: .none)
                if let refusal = first.refusal { throw GroupDirectoryError(refusal) }
            } catch let refused as GroupEntityRefused {
                throw GroupDirectoryError(refused.code)
            }
            let (book, _) = try await directoryLedger()
            applyLedgerWindow(definition, reading: await book.reading)
            try await foundCells(definition)
            if let refusal = entry(for: anchor)?.state.refusal {
                throw GroupDirectoryError(refusal)
            }
            return definition
        }
        return definition
    }

    private func foundThroughGroupCell(_ definition: GroupDefinition, founder: Identity) async throws {
        guard let entry = entry(for: definition.anchor), let uuid = entry.state.groupCellUUID,
              let group = await resolver.liveNamedCell(named: definition.names.group) as? GroupEntityCell,
              group.uuid == uuid else {
            throw GroupDirectoryError(.notRegistered)
        }
        let request = Agreement(owner: group.storedOwnerIdentity)
        request.name = "Founder of the group"
        request.grants = [Grant(keypath: GroupEntityContract.genesisCreate, permission: "-w--")]
        request.conditions = [GroupEntityCell.admissionCondition]
        request.duration = 60 * 60
        guard await group.addAgreement(request, for: founder) == .signed else {
            throw GroupDirectoryError(.notRegistered)
        }
        let sealHash = try definition.expectedSealHash().base64EncodedString()
        do {
            _ = try await group.set(
                keypath: GroupEntityContract.genesisCreate,
                value: .object([GroupEntityCell.GenesisField.sealHash: .string(sealHash)]),
                requester: founder)
        } catch let error as GroupEntityCellError {
            throw GroupDirectoryError(error.reasonCode)
        }
    }

    /// Gives a reservation back: the ledger releases the anchor and names and
    /// custody withdraws the keys. Only the creator's own, and only before
    /// cells are recorded.
    func cancelCreation(anchor: GroupAnchor, creator: IdentityPublicKeyDescriptor) async throws {
        try await withStartGate {
            let (_, view) = try await directoryLedger()
            guard let group = view.group(anchor), let declared = group.creator,
                  GroupKeyMaterial.same(declared, creator), group.isAbandoned == false,
                  group.declaration != nil else {
                throw GroupDirectoryError.reservationNotFound
            }
            guard group.cells == nil else { throw GroupDirectoryError.cellsAlreadyRecorded }
            try await appendForDirectory(.released(anchor), actor: nodeOwnerKey) {
                $0.group(anchor)?.declaration == nil
            }
            locked { creationChallenges[anchor] = nil }
            try? await adapters.custody.discard(for: anchor)
        }
    }

    /// Releases every reservation whose time has run out without cells, and
    /// withdraws its keys. A ledger that cannot be written leaves them for
    /// the next call; an expired reservation is never founded anyway.
    func releaseExpiredReservations() async {
        guard let (_, view) = try? await directoryLedger() else { return }
        let now = context.now
        for group in view.groups {
            guard group.isAbandoned == false, group.cells == nil,
                  let declaration = group.declaration, declaration.kind == .reserved,
                  group.isOpenReservation(now: now) == false else {
                continue
            }
            let anchor = group.anchor
            if (try? await appendForDirectory(.released(anchor), actor: nodeOwnerKey, landed: {
                $0.group(anchor)?.declaration == nil
            })) != nil {
                locked { creationChallenges[anchor] = nil }
                try? await adapters.custody.discard(for: anchor)
            }
        }
    }

    /// A group created from a surface whose cells are recorded and that was
    /// not founded before its reservation ran out is abandoned: its cells
    /// are left in place and never served, its keys are withdrawn, and its
    /// anchor and names are never used again.
    func settleIncompleteCreation(_ anchor: GroupAnchor) async {
        guard let (_, view) = try? await directoryLedger(), let group = view.group(anchor),
              group.creator != nil, group.cells != nil, group.isActive == false, group.isAbandoned == false,
              let expiresAt = group.declaration?.expiresAt, let until = GroupDefinition.date(expiresAt),
              context.now >= until else {
            return
        }
        // Founded after all: the sealed vault in storage says so.
        if await status(of: anchor) == .ready {
            return
        }
        guard (try? await appendForDirectory(.abandoned(anchor), actor: nodeOwnerKey, landed: {
            $0.group(anchor)?.isAbandoned == true
        })) != nil else {
            return
        }
        try? await adapters.custody.discard(for: anchor)
        _ = try? refuse(anchor, .definitionConflict)
    }
}
