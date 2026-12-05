// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// What a host gives the group entity, and what CellBase ships for a host
// that gives nothing. Each shipped value fails closed: an approval is
// refused, a recipient is not found, a non-exportable key is not served by a
// software key, a group is not created from a surface. None of them can turn
// a restart into a new group.
//
// Nothing here names a group, and nothing here knows WebAuthn, an account
// table or a web framework: those are the host's side of these protocols.

/// A refusal with one of the group entity's fixed codes.
public struct GroupEntityRefused: Error, Equatable, Sendable {
    public let code: GroupEntityRefusal

    public init(_ code: GroupEntityRefusal) {
        self.code = code
    }
}

// MARK: - Fresh authentication

/// Verifies that the person behind an approval was present when it was made.
public protocol GroupApprovalFreshAuthVerifying: Sendable {
    /// False for a verifier that verifies nothing. The group then answers
    /// `fresh_auth_unavailable` without asking it. A host's own verifier
    /// leaves the default, which is true.
    var isAvailable: Bool { get }

    /// Must check: clientDataJSON.type is "webauthn.get", its challenge is
    /// `expectedChallenge`, origin and rpId are this deployment's, user
    /// verification is set, and the signature verifies under a passkey
    /// registered to the account behind `approver.uuid`.
    ///
    /// `expectedChallenge` is `GroupApprovalChallenge.challenge` over the
    /// proposal, the decision, the approver and the nonce the group cell
    /// issued for this one answer. The cell checks the nonce; the verifier
    /// checks that the passkey answered this challenge.
    func verify(
        evidence: IdentityLinkFreshAuthEvidence,
        expectedChallenge: Data,
        approver: IdentityPublicKeyDescriptor,
        now: Date
    ) async -> Bool
}

public extension GroupApprovalFreshAuthVerifying {
    var isAvailable: Bool { true }
}

/// The verifier of a host that has none. Every approval, and every creation
/// of a group, is refused.
public struct RefusingFreshAuthVerifier: GroupApprovalFreshAuthVerifying {
    /// What a group answers when its host has this verifier.
    public static let refusalCode = "fresh_auth_unavailable"

    public init() {}

    public var isAvailable: Bool { false }

    public func verify(
        evidence: IdentityLinkFreshAuthEvidence,
        expectedChallenge: Data,
        approver: IdentityPublicKeyDescriptor,
        now: Date
    ) async -> Bool {
        false
    }
}

// MARK: - Recipients

/// Turns a reference an owner typed (today an identity id; a host's
/// directory decides what else it knows) into the recipient's public
/// descriptor. No group invitation source exists yet, so no surface or
/// description promises an invitation code.
public protocol GroupRecipientResolving: Sendable {
    /// False for a resolver that knows nobody. The group then answers
    /// `recipient_resolver_unavailable` without asking it. A host's own
    /// resolver leaves the default, which is true.
    var isAvailable: Bool { get }

    /// The recipient's public descriptor, and a label for the host's own
    /// use. The group names the recipient by the descriptor's display name
    /// only, never by the label, and words one without a name itself.
    func resolve(
        reference: String,
        requester: Identity
    ) async -> (descriptor: IdentityPublicKeyDescriptor, label: String)?

    /// Whether the recipient `reference` names has accepted the invitation
    /// it names, as the host's directory knows it: nil when it does not know
    /// (an identity id, or a directory that keeps no invitations). Asked
    /// only after `resolve` found the recipient; it shows the owner a fact
    /// and decides nothing.
    func invitationAccepted(reference: String, requester: Identity) async -> Bool?
}

public extension GroupRecipientResolving {
    var isAvailable: Bool { true }

    func invitationAccepted(reference: String, requester: Identity) async -> Bool? { nil }
}

/// The recipient directory of a host that has none. Nobody is found.
public struct NoRecipientDirectory: GroupRecipientResolving {
    /// What a group answers when its host has this directory.
    public static let refusalCode = "recipient_resolver_unavailable"

    public init() {}

    public var isAvailable: Bool { false }

    public func resolve(
        reference: String,
        requester: Identity
    ) async -> (descriptor: IdentityPublicKeyDescriptor, label: String)? {
        nil
    }
}

// MARK: - Key custody

/// Whether keys a custody provisions are still there after a restart.
public enum GroupKeyDurability: String, Sendable {
    case durable
    case ephemeral
}

/// The two public keys of a group whose keys custody has just made.
public struct GroupProvisionedKeys: Equatable, Sendable {
    public let cellOwnerKey: IdentityPublicKeyDescriptor
    public let custodianKey: IdentityPublicKeyDescriptor

    public init(cellOwnerKey: IdentityPublicKeyDescriptor, custodianKey: IdentityPublicKeyDescriptor) {
        self.cellOwnerKey = cellOwnerKey
        self.custodianKey = custodianKey
    }
}

/// Why custody did not hand out, make or withdraw a key. Fixed codes.
public enum GroupKeyCustodyError: String, Error, Equatable, Sendable, CaseIterable {
    /// Custody holds no key for the group, or cannot sign with it.
    case unavailable = "custodian_unavailable"
    /// Custody holds a key for the group, and it is not the expected one.
    case keyNotExpected = "custodian_key_not_expected"
    /// The group's keys were withdrawn. They are not handed out again.
    case discarded = "keys_discarded"
    /// A key already exists where a new one was to be made. Nothing is
    /// reused and nothing is replaced.
    case alreadyProvisioned = "keys_already_provisioned"
    case provisionFailed = "key_provision_failed"

    /// The code a group answers with.
    public var refusal: GroupEntityRefusal {
        switch self {
        case .keyNotExpected: return .custodianKeyNotExpected
        case .unavailable, .discarded, .alreadyProvisioned, .provisionFailed: return .custodianUnavailable
        }
    }
}

/// Holds the organization keys of the groups on a node.
public protocol OrganizationKeyCustodyProviding: Sendable {
    var durability: GroupKeyDurability { get }
    /// True when a key this custody serves can leave it (a software key). A
    /// group that requires a non-exportable key is then refused before any
    /// key is asked for.
    var keysAreExportable: Bool { get }
    /// The custodian of one group. Never makes a key. Throws when custody
    /// holds no key for `anchor` or holds another key than `key`.
    func custodian(
        for anchor: GroupAnchor, expecting key: IdentityPublicKeyDescriptor
    ) async throws -> any OrganizationKeyCustodian
    /// Makes the two keys of a new group. Called only on an explicit act: a
    /// node owner preparing a declaration, or a creation after a
    /// reservation. Never called by start or restore.
    func provision(for anchor: GroupAnchor) async throws -> GroupProvisionedKeys
    /// Withdraws the keys of a group that was never founded. Only for keys
    /// never used in a seal.
    func discard(for anchor: GroupAnchor) async throws
}

public extension OrganizationKeyCustodyProviding {
    /// The custodian a group may run on, or a refusal. A host cannot replace
    /// this check: it is not a requirement of the protocol.
    ///
    /// Refuses `software_key_not_allowed` when the definition requires a
    /// non-exportable key and custody, or the custodian it returned, holds an
    /// exportable one; `custodian_key_not_expected` when the custodian's key
    /// is not the definition's; `custodian_unavailable` for anything else
    /// that goes wrong.
    func verifiedCustodian(for definition: GroupDefinition) async throws -> any OrganizationKeyCustodian {
        let softwareAllowed = definition.keyCustody == .softwareTestKeyAllowed
        guard softwareAllowed || keysAreExportable == false else {
            throw GroupEntityRefused(.softwareKeyNotAllowed)
        }
        let custodian: any OrganizationKeyCustodian
        do {
            custodian = try await self.custodian(for: definition.anchor, expecting: definition.custodianKey)
        } catch let error as GroupKeyCustodyError {
            throw GroupEntityRefused(error.refusal)
        } catch {
            throw GroupEntityRefused(.custodianUnavailable)
        }
        guard softwareAllowed || custodian.keyIsExportable == false else {
            throw GroupEntityRefused(.softwareKeyNotAllowed)
        }
        guard let key = try? await custodian.publicKey() else {
            throw GroupEntityRefused(.custodianUnavailable)
        }
        guard GroupKeyMaterial.same(key, definition.custodianKey) else {
            throw GroupEntityRefused(.custodianKeyNotExpected)
        }
        return custodian
    }
}

/// Compares public keys. A descriptor's display name is a label and is not
/// part of the key.
public enum GroupKeyMaterial {
    public static func same(_ a: IdentityPublicKeyDescriptor, _ b: IdentityPublicKeyDescriptor) -> Bool {
        a.uuid == b.uuid && a.uuid.isEmpty == false
            && a.publicKey == b.publicKey && a.publicKey.isEmpty == false
            && a.algorithm == b.algorithm && a.curveType == b.curveType
    }

    /// The fingerprint `Identity.signingPublicKeyFingerprint` gives the
    /// identity that holds this key. nil for a descriptor without a key.
    public static func fingerprint(of descriptor: IdentityPublicKeyDescriptor) -> String? {
        guard descriptor.publicKey.isEmpty == false else { return nil }
        return [
            descriptor.algorithm.rawValue,
            descriptor.curveType.rawValue,
            descriptor.publicKey.base64EncodedString(),
        ].joined(separator: ":")
    }
}

/// What a host states when it lets software keys hold organization keys.
public enum ExportableKeyAcknowledgement: Sendable {
    /// The keys can be read by whoever runs the node. For test deployments only.
    case exportableTestKey
}

/// Organization keys as software keys in an identity vault. The operator
/// holds every key it serves, so it serves only groups whose definition
/// allows a software test key, and every such group shows a key note.
///
/// A group's keys are the identities at its anchor's two contexts
/// (`GroupAnchor.ownerContext`, `.custodianContext`). Looking a key up never
/// creates one.
public final class SoftwareTestKeyCustody: OrganizationKeyCustodyProviding, @unchecked Sendable {
    public let durability: GroupKeyDurability
    public let keysAreExportable = true

    private let vault: IdentityVaultProtocol
    private let lock = NSLock()
    private var discarded: Set<GroupAnchor> = []
    /// The end of the line of provisions. One runs at a time.
    private var lastProvision: Task<Void, Never>?

    /// - Parameters:
    ///   - vault: The identity vault that holds the keys. A reference type.
    ///   - durable: Whether that vault still holds a key it made after a
    ///     restart. Stated by the host; with false no group is created from
    ///     a surface (`key_store_not_durable`).
    public init(vault: IdentityVaultProtocol, durable: Bool, acknowledging: ExportableKeyAcknowledgement) {
        self.vault = vault
        self.durability = durable ? .durable : .ephemeral
    }

    public func custodian(
        for anchor: GroupAnchor, expecting key: IdentityPublicKeyDescriptor
    ) async throws -> any OrganizationKeyCustodian {
        guard isDiscarded(anchor) == false else {
            throw GroupKeyCustodyError.discarded
        }
        guard let identity = await vault.identity(for: anchor.custodianContext, makeNewIfNotFound: false),
              let held = try? IdentityLinkProtocolService.descriptor(for: identity) else {
            throw GroupKeyCustodyError.unavailable
        }
        guard GroupKeyMaterial.same(held, key) else {
            throw GroupKeyCustodyError.keyNotExpected
        }
        // The identity must sign through this very vault, and must be able
        // to: a descriptor somebody put at the context is not a key.
        guard let signingVault = identity.identityVault,
              (signingVault as AnyObject) === (vault as AnyObject),
              await IdentitySigningChallenge.proveControl(
                of: identity,
                domain: "GroupEntity",
                resource: anchor.custodianContext,
                action: "custodian",
                audience: "SoftwareTestKeyCustody"
              ) else {
            throw GroupKeyCustodyError.unavailable
        }
        return SoftwareOrganizationKeyCustodian(identity: identity)
    }

    /// Makes the cell owner and the custodian identity of a new group. If
    /// either context already holds an identity nothing is made: an anchor
    /// whose keys exist is not a new group. If the second key cannot be made
    /// the first stays in the vault and the anchor cannot be provisioned
    /// again.
    ///
    /// Provisions through one custody object run one at a time, so of two
    /// that ask for the same anchor at once exactly one is given keys and
    /// the other is refused `keys_already_provisioned`. Two custody objects
    /// on one vault are not kept apart: a host makes one per vault.
    public func provision(for anchor: GroupAnchor) async throws -> GroupProvisionedKeys {
        try await enqueueProvision(for: anchor).value
    }

    private func enqueueProvision(for anchor: GroupAnchor) -> Task<GroupProvisionedKeys, Error> {
        lock.lock()
        defer { lock.unlock() }
        let previous = lastProvision
        let work = Task<GroupProvisionedKeys, Error> {
            await previous?.value
            return try await self.provisionAlone(for: anchor)
        }
        lastProvision = Task { _ = try? await work.value }
        return work
    }

    private func provisionAlone(for anchor: GroupAnchor) async throws -> GroupProvisionedKeys {
        guard isDiscarded(anchor) == false else {
            throw GroupKeyCustodyError.discarded
        }
        let ownerHeld = await vault.identity(for: anchor.ownerContext, makeNewIfNotFound: false)
        let custodianHeld = await vault.identity(for: anchor.custodianContext, makeNewIfNotFound: false)
        guard ownerHeld == nil, custodianHeld == nil else {
            throw GroupKeyCustodyError.alreadyProvisioned
        }
        guard let owner = await vault.identity(for: anchor.ownerContext, makeNewIfNotFound: true),
              let custodian = await vault.identity(for: anchor.custodianContext, makeNewIfNotFound: true),
              let ownerKey = try? IdentityLinkProtocolService.descriptor(for: owner),
              let custodianKey = try? IdentityLinkProtocolService.descriptor(for: custodian),
              ownerKey.uuid != custodianKey.uuid,
              ownerKey.publicKey != custodianKey.publicKey,
              ownerKey.publicKey.isEmpty == false,
              custodianKey.publicKey.isEmpty == false else {
            throw GroupKeyCustodyError.provisionFailed
        }
        return GroupProvisionedKeys(cellOwnerKey: ownerKey, custodianKey: custodianKey)
    }

    /// Withdraws the group's keys from use: after this call neither
    /// `custodian(for:expecting:)` nor `provision(for:)` answers for the
    /// anchor in this process. The identity vault protocol has no way to
    /// remove an identity, so the key itself stays in the vault. What keeps
    /// it out of use after a restart is the node ledger, which never serves
    /// a released or abandoned anchor again.
    public func discard(for anchor: GroupAnchor) async throws {
        markDiscarded(anchor)
    }

    private func isDiscarded(_ anchor: GroupAnchor) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return discarded.contains(anchor)
    }

    private func markDiscarded(_ anchor: GroupAnchor) {
        lock.lock()
        defer { lock.unlock() }
        discarded.insert(anchor)
    }
}

// MARK: - Ledger anchoring

/// Somewhere outside the node that remembers the newest ledger head.
public protocol GroupLedgerHeadAnchoring: Sendable {
    /// Publishes a head after an append. Throwing means the head is not
    /// known to be anchored.
    func publish(_ head: GroupLedgerHead) async throws
    /// The newest head published, or nil when none ever was. Throwing means
    /// the anchor did not answer; that is never read as "none".
    func latest() async throws -> GroupLedgerHead?
}

/// What a host states when the ledger head is pinned only on the node itself.
public enum SameNodeTrustTier: Sendable {
    /// Whoever holds the node's disk can cut the ledger back to an older
    /// head the node once signed, and the node does not see it.
    case pinOnSameDisk
}

/// How far a group's anchor reaches. Shown in every group's state.
public enum GroupTrustTier: String, Codable, Sendable, CaseIterable {
    /// The definition is in the start-time files.
    case pinned = "pinned"
    case sameNode = "same_node"
    case externallyAnchored = "externally_anchored"
}

public enum GroupLedgerAnchoring: Sendable {
    case external(any GroupLedgerHeadAnchoring)
    case sameNode(acknowledging: SameNodeTrustTier)

    /// The tier of a group that depends on the ledger alone.
    public var ledgerTier: GroupTrustTier {
        switch self {
        case .external: return .externallyAnchored
        case .sameNode: return .sameNode
        }
    }

    /// The tier one group shows: `pinned` when its definition came from the
    /// start-time files, the ledger's tier otherwise.
    public func tier(for trust: GroupTrustAnchor) -> GroupTrustTier {
        switch trust {
        case .pinned: return .pinned
        case .nodeLedger: return ledgerTier
        }
    }

    /// The head known outside the node: nil on the same-node tier and when
    /// nothing was ever published. Throws when the external anchor did not
    /// answer; the ledger is then unavailable, never taken as it stands.
    public func externalHead() async throws -> GroupLedgerHead? {
        switch self {
        case .sameNode: return nil
        case .external(let anchor): return try await anchor.latest()
        }
    }
}

// MARK: - Creation

/// Who may create a group from a surface.
public enum GroupCreationPolicy: Equatable, Sendable {
    case closed
    case nodeOwnerApproval(maxGroupsPerCreator: Int)
    case credential(type: String, trustContext: String, maxGroupsPerCreator: Int)

    public var isClosed: Bool {
        if case .closed = self { return true }
        return false
    }

    /// How many groups, reserved and active together, one creator may hold.
    /// nil when creation is closed. A limit below one is no group.
    public var maximumGroupsPerCreator: Int? {
        switch self {
        case .closed: return nil
        case .nodeOwnerApproval(let limit): return max(0, limit)
        case .credential(_, _, let limit): return max(0, limit)
        }
    }

    /// Why a creator who holds `held` groups may not start one more, or nil.
    /// Admission to the surface itself is the directory's Agreement.
    public func refusal(forCreatorHolding held: Int) -> GroupEntityRefusal? {
        guard let limit = maximumGroupsPerCreator else { return .creationClosed }
        return held >= 0 && held < limit ? nil : .creationLimit
    }
}

// MARK: - Delivery

/// Tells a recipient that a credential waits for them. It is handed where
/// the credential is and who it is for, never the credential: that leaves
/// the group only through `credentials.mine`, to the holder who proves the
/// key.
public struct GroupCredentialNotice: Equatable, Sendable {
    public let anchor: GroupAnchor
    /// `cell:///<name>` of the group cell the holder reads it from.
    public let groupEndpoint: String
    public let credentialID: String
    public let credentialType: String
    public let recipient: IdentityPublicKeyDescriptor

    public init(
        anchor: GroupAnchor, groupEndpoint: String, credentialID: String, credentialType: String,
        recipient: IdentityPublicKeyDescriptor
    ) {
        self.anchor = anchor
        self.groupEndpoint = groupEndpoint
        self.credentialID = credentialID
        self.credentialType = credentialType
        self.recipient = recipient
    }
}

public enum GroupCredentialDeliveryOutcome: String, Sendable, CaseIterable {
    /// The recipient was told.
    case notified = "notified"
    /// Nobody was told. The holder finds the credential when they look.
    case holderFetch = "holder_fetch"
}

public protocol GroupCredentialDelivering: Sendable {
    /// Called after a credential is issued and stored. It cannot fail the
    /// issue: whatever happens here, the credential exists.
    func notify(_ notice: GroupCredentialNotice) async -> GroupCredentialDeliveryOutcome
}

/// Delivery of a host that sends nothing. The holder reads the credential
/// through `credentials.mine`.
public struct HolderFetchOnly: GroupCredentialDelivering {
    public init() {}

    public func notify(_ notice: GroupCredentialNotice) async -> GroupCredentialDeliveryOutcome {
        .holderFetch
    }
}

// MARK: - A second name authority

/// What an authority says about a cell name.
public enum GroupNameMapping: Equatable, Sendable {
    /// A stored cell belongs to this name.
    case mapped
    case notMapped
    /// The authority did not answer.
    case unavailable

    /// What two authorities say together. "Mapped" from either is mapped: a
    /// name with a stored cell is never a new group. When neither says so
    /// and either did not answer, the answer is not known.
    public func combined(with other: GroupNameMapping) -> GroupNameMapping {
        if self == .mapped || other == .mapped { return .mapped }
        if self == .unavailable || other == .unavailable { return .unavailable }
        return .notMapped
    }
}

/// A host that keeps its own mapping from cell names to stored cells adds it
/// beside the node ledger. It can only add "mapped"; it cannot take a
/// mapping the ledger holds away.
public protocol GroupNameAuthority: Sendable {
    func mapping(forCellNamed name: String) async -> GroupNameMapping
}

// MARK: - The adapters of one host

/// Everything a host gives the group entity. Fixed for the life of the host
/// and stored with every group it registers.
///
/// Every parameter but the last is required, so a host states each choice.
/// The shipped values are one line each and fail closed:
/// `RefusingFreshAuthVerifier()`, `NoRecipientDirectory()`,
/// `SoftwareTestKeyCustody(vault:durable:acknowledging:)`,
/// `FileGroupNodeAnchorStore(directory:)`, `.sameNode(acknowledging:)`,
/// `.closed`, `HolderFetchOnly()`.
///
/// There is no clock here. A group's clock is the system's.
public struct GroupHostAdapters: Sendable {
    public let freshAuth: any GroupApprovalFreshAuthVerifying
    public let recipients: any GroupRecipientResolving
    public let custody: any OrganizationKeyCustodyProviding
    public let nodeAnchor: any GroupNodeAnchorStoring
    public let ledgerAnchoring: GroupLedgerAnchoring
    public let creation: GroupCreationPolicy
    public let delivery: any GroupCredentialDelivering
    public let additionalNameAuthority: (any GroupNameAuthority)?

    public init(
        freshAuth: any GroupApprovalFreshAuthVerifying,
        recipients: any GroupRecipientResolving,
        custody: any OrganizationKeyCustodyProviding,
        nodeAnchor: any GroupNodeAnchorStoring,
        ledgerAnchoring: GroupLedgerAnchoring,
        creation: GroupCreationPolicy,
        delivery: any GroupCredentialDelivering,
        additionalNameAuthority: (any GroupNameAuthority)? = nil
    ) {
        self.freshAuth = freshAuth
        self.recipients = recipients
        self.custody = custody
        self.nodeAnchor = nodeAnchor
        self.ledgerAnchoring = ledgerAnchoring
        self.creation = creation
        self.delivery = delivery
        self.additionalNameAuthority = additionalNameAuthority
    }

    /// Whether a stored cell belongs to `name`, asking the host's own
    /// authority beside what the ledger says.
    public func nameMapping(forCellNamed name: String, ledger: GroupNameMapping) async -> GroupNameMapping {
        guard let authority = additionalNameAuthority else { return ledger }
        return ledger.combined(with: await authority.mapping(forCellNamed: name))
    }
}
