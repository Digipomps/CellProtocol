// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Scopes i en `IdentityLinkRecord` som gjør at den lenkede identiteten handler *som* entiteten.
/// Alt annet feiler lukket i resolveren.
public enum IdentityLinkScope {
    public static let sameEntity = "same_entity"
    /// Navnet tidlige fixtures og Binding brukte; behandles likt med `same_entity`.
    public static let legacyEntityAuth = "entity-auth"

    /// purpose://candidate.entitetsutvidelse.one-vocabulary
    /// The one list: every scope a link can carry that CellBase acts on. A
    /// surface that lets a person ask for or approve a link offers these and
    /// no others. A scope outside the list is carried in the record and
    /// gives nothing.
    public static let enforced = [sameEntity]

    /// Older spellings of a scope in `enforced`, read and never offered.
    public static let legacySpellings = [legacyEntityAuth: sameEntity]

    public static func grantsSameEntity(_ scopes: [String]) -> Bool {
        scopes.contains(sameEntity) || scopes.contains(legacyEntityAuth)
    }
}

/// Runtime-registeret resolveren spør: «er denne identiteten lenket som samme entitet som eieren?»
///
/// Bare EntityAnchor skriver hit — enten med et `IdentityLinkCompletionResult` (som bare finnes
/// etter `IdentityLinkProtocolService.verifyCompletion`) eller ved gjenoppretting fra sitt eget
/// lager. En rå `IdentityLinkRecord` kan ikke registreres utenfra; det er poenget.
/// Runtime-policy et scaffold installerer ved oppstart. EntityAnchor håndhever den ved
/// `identityLinks.completeEnrollment`, så en fullføring som går utenom web-ruten (bridge,
/// direkte set) møter samme krav om passkey-bevis.
public actor IdentityLinkRuntimePolicy {
    public static let shared = IdentityLinkRuntimePolicy()

    public private(set) var requireFreshAuthEvidence: Bool = false
    public private(set) var freshAuthVerifier: IdentityLinkFreshAuthVerifier?
    /// purpose://candidate.entitetsutvidelse.issued-with-fresh-passkey:
    /// who this host is. When set, the anchor uses these for every link
    /// ceremony and admission, and ignores what the submitted envelope says
    /// it expects. A host that sets none keeps the envelope's own values.
    public private(set) var hostAudience: String?
    public private(set) var hostOrigin: String?
    /// Verifies the passkey confirmation inside a link credential shown by a
    /// key this host has not seen before.
    public private(set) var admissionFreshAuthVerifier: EntityLinkAdmissionFreshAuthVerifier?

    public init() {}

    public func install(
        requireFreshAuthEvidence: Bool, freshAuthVerifier: IdentityLinkFreshAuthVerifier?,
        hostAudience: String? = nil, hostOrigin: String? = nil,
        admissionFreshAuthVerifier: EntityLinkAdmissionFreshAuthVerifier? = nil
    ) {
        self.requireFreshAuthEvidence = requireFreshAuthEvidence
        self.freshAuthVerifier = freshAuthVerifier
        self.hostAudience = hostAudience
        self.hostOrigin = hostOrigin
        self.admissionFreshAuthVerifier = admissionFreshAuthVerifier
    }

    public func reset() {
        requireFreshAuthEvidence = false
        freshAuthVerifier = nil
        hostAudience = nil
        hostOrigin = nil
        admissionFreshAuthVerifier = nil
    }
}

/// Process-local observation of one exact active registry record/incarnation.
/// Not Codable and not an authentication, ownership or same-Entity grant. The
/// application must capture it during its existing authenticated admission and
/// retain this original value across awaits, never recapture on a stale result.
public struct IdentityLinkContactRevision: Sendable {
    public let ownerUUID: String
    public let record: IdentityLinkRecord
    fileprivate let registryID: UUID
    fileprivate let generation: UUID

    fileprivate init(ownerUUID: String, record: IdentityLinkRecord, registryID: UUID, generation: UUID) {
        self.ownerUUID = ownerUUID; self.record = record
        self.registryID = registryID; self.generation = generation
    }
}

/// Exact registration ownership, never a serializable or reusable capability.
public struct IdentityLinkContactAttachment: Equatable, Sendable {
    fileprivate let registryID: UUID
    fileprivate let ownerUUID: String
    fileprivate let linkID: String
    fileprivate let generation: UUID
    fileprivate let registrationID: UUID
}

public actor IdentityLinkRegistry {
    public static let shared = IdentityLinkRegistry()
    /// Hard bounds on retained registrations, including expired operations
    /// awaiting explicit owner cleanup. No eviction of another live operation.
    public static let maximumContactOperationsPerLink = 64
    public static let maximumContactRegistrations = 256

    private var linksByOwner: [String: [String: IdentityLinkRecord]] = [:]
    // Derived from a verified seal/record pair, never from a link ID convention
    // or from the linked identity being its own issuer. Keep the record in
    // linksByOwner: sameEntityLink is also the genesis authorization lookup.
    private var verifiedGenesisByOwner: [String: IdentityLinkRecord] = [:]
    // Incarnations/attachments are derived runtime state on this existing
    // registry, not another source of identity/link authority. Every write
    // starts a new incarnation, even a replacement with identical record bytes.
    private let contactRegistryID = UUID()
    private var contactRevisionsByOwner: [String: [String: UUID]] = [:]
    private struct ContactRegistration {
        let lease: ContactOperationLease
        let attachment: IdentityLinkContactAttachment
    }
    private var contactOperationsByOwner: [String: [String: [ObjectIdentifier: ContactRegistration]]] = [:]
    private var contactRegistrationCount = 0
    // purpose://candidate.informasjonssystemer-gruppeentitet.genesis:
    // owners that are organization entities, with the machine identities
    // (vault, server) that may act as them. A person never becomes the same
    // entity as an organization; people act through approvals and mandates.
    private var organizationMachineIdentitiesByOwner: [String: Set<String>] = [:]
    // The owner key an anchor holds for its entity. Without it the owner key
    // is not counted among the entity's whole keys in `sameEntityMatch`.
    private var ownerKeysByOwner: [String: IdentityPublicKeyDescriptor] = [:]
    /// purpose://candidate.entitetsutvidelse.status-list: the newest verified
    /// status list per entity, with who the owner key pointed out to sign it.
    private var statusByOwner: [String: (envelope: EntityLinkStatusEnvelope, issuedAt: Date)] = [:]
    /// The registry's clock. Tests move it; nothing else sets it.
    private var clock: @Sendable () -> Date = { Date() }

    func setClock(_ clock: @escaping @Sendable () -> Date) {
        self.clock = clock
    }

    public init() {}

    /// Marks `ownerUUID` as an organization. From now on `sameEntityLink`
    /// returns only links to the listed machine identities for this owner.
    public func markOrganization(ownerUUID: String, machineIdentityUUIDs: Set<String>) {
        organizationMachineIdentitiesByOwner[ownerUUID] = machineIdentityUUIDs
    }

    public func isOrganization(ownerUUID: String) -> Bool {
        organizationMachineIdentitiesByOwner[ownerUUID] != nil
    }

    // MARK: Which entity

    /// A UUID is a name anyone can write down, so an entity is filed here by
    /// its owner key: UUID and signing key together. An anchor made for
    /// another key under the same UUID is another entity. It can neither read
    /// nor replace what this one holds.
    ///
    /// The methods that take `owner:` are the ones an anchor and a cell use.
    /// The methods that take only `ownerUUID:` remain for hosts and tests that
    /// know only the UUID. Given a bare UUID they go to the owner key last
    /// bound to it with `bindOwnerKey`, else to what is filed under the bare
    /// name, else to the owner key an anchor most recently filed for it. They
    /// are name lookups, not proof of who owns what.
    public static func ownerRef(_ owner: IdentityPublicKeyDescriptor) -> String {
        owner.uuid + "#" + owner.publicKey.base64EncodedString()
    }

    private static func plainUUID(_ ownerRef: String) -> String {
        ownerRef.firstIndex(of: "#").map { String(ownerRef[..<$0]) } ?? ownerRef
    }

    private var latestRefByUUID: [String: String] = [:]

    private var boundKeyByUUID: [String: IdentityPublicKeyDescriptor] = [:]

    private func resolved(_ owner: String) -> String {
        if owner.contains("#") { return owner }
        if linksByOwner[owner] != nil { return owner }
        if let bound = boundKeyByUUID[owner] { return Self.ownerRef(bound) }
        return latestRefByUUID[owner] ?? owner
    }

    /// The owner key of one filing: the key in the name, or for what is
    /// filed under a bare UUID the key last bound to it with `bindOwnerKey`.
    private func ownerKey(of filing: String) -> IdentityPublicKeyDescriptor? {
        filing.contains("#") ? ownerKeysByOwner[filing] : boundKeyByUUID[filing]
    }

    /// For a host that files under the bare UUID: names the owner key of
    /// that filing. The last key named counts. The descriptor must be an owner
    /// identity the host itself holds, never a value taken from a request.
    /// Anchors do not call this: they file under their own owner key.
    public func bindOwnerKey(ownerUUID: String, descriptor: IdentityPublicKeyDescriptor) {
        guard ownerUUID == descriptor.uuid || ownerUUID == Self.ownerRef(descriptor),
              file(descriptor) != nil else { return }
        boundKeyByUUID[descriptor.uuid] = descriptor
    }

    private func file(_ owner: IdentityPublicKeyDescriptor) -> String? {
        guard owner.uuid.isEmpty == false, owner.publicKey.isEmpty == false else { return nil }
        let ref = Self.ownerRef(owner)
        ownerKeysByOwner[ref] = owner
        latestRefByUUID[owner.uuid] = ref
        return ref
    }

    /// The anchor's writes: the write of the same name below, filed under the
    /// anchor's own owner key. False, and nothing written, for an owner that
    /// shows no key.
    @discardableResult
    public func register(owner: IdentityPublicKeyDescriptor, completion: IdentityLinkCompletionResult) -> Bool {
        guard let ref = file(owner) else { return false }
        register(ownerUUID: ref, completion: completion)
        return true
    }

    @discardableResult
    public func admit(owner: IdentityPublicKeyDescriptor, record: IdentityLinkRecord) -> Bool {
        guard let ref = file(owner) else { return false }
        admit(ownerUUID: ref, record: record)
        return true
    }

    @discardableResult
    public func restore(owner: IdentityPublicKeyDescriptor, records: [IdentityLinkRecord], genesisSeal: EntityGenesisSeal? = nil) -> Bool {
        guard let ref = file(owner) else { return false }
        restore(ownerUUID: ref, records: records, genesisSeal: genesisSeal)
        return true
    }

    @discardableResult
    public func revoke(owner: IdentityPublicKeyDescriptor, linkID: String, revokedAt: String) -> Bool {
        guard let ref = file(owner) else { return false }
        revoke(ownerUUID: ref, linkID: linkID, revokedAt: revokedAt)
        return true
    }

    public func acceptStatus(owner: IdentityPublicKeyDescriptor, envelope: EntityLinkStatusEnvelope, now: Date? = nil) async throws {
        guard let ref = file(owner) else { throw EntityLinkStatusError.ownerKeyUnknown }
        try await exactAcceptStatus(ownerUUID: ref, envelope: envelope, now: now)
    }

    public func standing(of record: IdentityLinkRecord, owner: IdentityPublicKeyDescriptor, now: Date? = nil) -> EntityLinkStanding {
        standing(of: record, ownerUUID: Self.ownerRef(owner), now: now)
    }

    /// The active links of the entity with exactly this owner key. A host that
    /// holds the owner identity asks this way, never by the UUID alone.
    public func activeLinks(owner: IdentityPublicKeyDescriptor) -> [IdentityLinkRecord] {
        guard owner.uuid.isEmpty == false, owner.publicKey.isEmpty == false else { return [] }
        return exactActiveLinks(ownerUUID: Self.ownerRef(owner))
    }

    /// What a cell asks: is the requester a whole key of the entity with
    /// exactly this owner key? Looks under the owner key, and under the bare
    /// UUID only when what is filed there is not bound to another key.
    public func sameEntityLink(
        owner: IdentityPublicKeyDescriptor,
        requesterUUID: String,
        requesterSigningKey: Data?,
        domain: String,
        now: Date? = nil
    ) -> IdentityLinkRecord? {
        guard owner.uuid.isEmpty == false, owner.publicKey.isEmpty == false else { return nil }
        if let link = exactSameEntityLink(
            ownerUUID: Self.ownerRef(owner), requesterUUID: requesterUUID,
            requesterSigningKey: requesterSigningKey, domain: domain, now: now) {
            return link
        }
        // What a host filed under the bare UUID never counts for another
        // owner key than the one the host bound to that filing.
        if let bound = boundKeyByUUID[owner.uuid], bound.publicKey != owner.publicKey { return nil }
        return exactSameEntityLink(
            ownerUUID: owner.uuid, requesterUUID: requesterUUID,
            requesterSigningKey: requesterSigningKey, domain: domain, now: now)
    }

    /// Takes a status list for the entity after verifying it against the
    /// owner key this host already knows. A list older than the one held, or
    /// an authority designated before the one held, is refused: nobody can
    /// roll the entity back to a time before a revocation.
    public func acceptStatus(ownerUUID: String, envelope: EntityLinkStatusEnvelope, now: Date? = nil) async throws {
        try await exactAcceptStatus(ownerUUID: resolved(ownerUUID), envelope: envelope, now: now)
    }

    private func exactAcceptStatus(ownerUUID: String, envelope: EntityLinkStatusEnvelope, now: Date? = nil) async throws {
        guard let ownerKey = ownerKey(of: ownerUUID) else {
            throw EntityLinkStatusError.ownerKeyUnknown
        }
        let issuedAt = try await EntityLinkStatus.verify(envelope, ownerKey: ownerKey, now: now ?? clock())
        if let held = statusByOwner[ownerUUID] {
            if held.envelope.designation != envelope.designation,
               envelope.designation.designatedAt <= held.envelope.designation.designatedAt {
                throw EntityLinkStatusError.designationOlderThanHeld
            }
            guard issuedAt >= held.issuedAt else {
                throw EntityLinkStatusError.listOlderThanHeld
            }
        }
        statusByOwner[ownerUUID] = (envelope, issuedAt)
    }

    public func heldStatus(ownerUUID: String) -> EntityLinkStatusEnvelope? {
        statusByOwner[resolved(ownerUUID)]?.envelope
    }

    /// Whether this host may use `record` right now. A link made by the
    /// ceremony here needs no list. An admitted one needs a list at most ten
    /// minutes old that names its credential.
    public func standing(of record: IdentityLinkRecord, ownerUUID: String, now: Date? = nil) -> EntityLinkStanding {
        exactStanding(of: record, ownerUUID: resolved(ownerUUID), now: now)
    }

    private func exactStanding(of record: IdentityLinkRecord, ownerUUID: String, now: Date? = nil) -> EntityLinkStanding {
        guard let credentialID = EntityLinkAdmission.credentialID(forAdmittedLinkID: record.linkID) else {
            return .madeHere
        }
        let now = now ?? clock()
        guard let held = statusByOwner[ownerUUID],
              now.timeIntervalSince(held.issuedAt) <= EntityLinkStatus.maxAge,
              held.issuedAt <= now.addingTimeInterval(EntityLinkStatus.clockSkew) else {
            return .noFreshList
        }
        return held.envelope.list.validCredentialIDs.contains(credentialID) ? .onFreshList : .notOnList
    }

    /// For the decision text when a linked key is refused: the admitted
    /// whole link that would have matched, and why it cannot be used now.
    /// Grants nothing.
    public func blockedAdmittedLink(
        requesterUUID: String, requesterSigningKey: Data?, domain: String, now: Date? = nil
    ) -> (ownerUUID: String, record: IdentityLinkRecord, standing: EntityLinkStanding)? {
        guard let signingKey = requesterSigningKey, signingKey.isEmpty == false else { return nil }
        let now = now ?? clock()
        for ownerUUID in linksByOwner.keys.sorted() {
            for record in (linksByOwner[ownerUUID] ?? [:]).values.sorted(by: { $0.linkID < $1.linkID })
            where record.status == .active && record.isCurrent(at: now) {
                guard record.linkedIdentity.uuid == requesterUUID,
                      record.linkedIdentity.publicKey == signingKey,
                      IdentityLinkScope.grantsSameEntity(record.approvedScopes),
                      record.approvedDomains.contains(domain),
                      record.entityBinding.mode == .localEntityAnchor else { continue }
                let standing = exactStanding(of: record, ownerUUID: ownerUUID, now: now)
                if standing.usable == false { return (Self.plainUUID(ownerUUID), record, standing) }
            }
        }
        return nil
    }

    public func register(ownerUUID named: String, completion: IdentityLinkCompletionResult) {
        let ownerUUID = resolved(named)
        retireContactOperations(ownerUUID: ownerUUID, linkID: completion.record.linkID)
        contactRevisionsByOwner[ownerUUID, default: [:]][completion.record.linkID] = UUID()
        linksByOwner[ownerUUID, default: [:]][completion.record.linkID] = completion.record
    }

    /// A link admitted from a portable credential that `EntityLinkAdmission`
    /// verified. A record this host already holds for the same link ID stays
    /// as it is when it is revoked: admission never undoes a revocation.
    public func admit(ownerUUID named: String, record: IdentityLinkRecord) {
        let ownerUUID = resolved(named)
        if let existing = linksByOwner[ownerUUID]?[record.linkID], existing.status != .active { return }
        retireContactOperations(ownerUUID: ownerUUID, linkID: record.linkID)
        contactRevisionsByOwner[ownerUUID, default: [:]][record.linkID] = UUID()
        linksByOwner[ownerUUID, default: [:]][record.linkID] = record
    }

    /// Gjenoppretting fra EntityAnchor sitt validerte lager. Erstatter alt for eieren.
    /// Et seal klassifiserer bare den eksakte recorden det verifiserer som genesis.
    /// Kalleren er fortsatt ansvarlig for å avvise ugyldige records før restore.
    public func restore(ownerUUID named: String, records: [IdentityLinkRecord], genesisSeal: EntityGenesisSeal? = nil) {
        let ownerUUID = resolved(named)
        var byLinkID: [String: IdentityLinkRecord] = [:]
        for record in records {
            byLinkID[record.linkID] = record
        }
        retireContactOperations(ownerUUID: ownerUUID)
        contactRevisionsByOwner[ownerUUID] = byLinkID.mapValues { _ in UUID() }
        linksByOwner[ownerUUID] = byLinkID
        verifiedGenesisByOwner[ownerUUID] = nil
        if let seal = genesisSeal,
           let record = byLinkID[seal.linkID],
           (try? EntityGenesisService.verify(seal: seal, record: record)) != nil {
            verifiedGenesisByOwner[ownerUUID] = record
        }
    }

    public func revoke(ownerUUID named: String, linkID: String, revokedAt: String) {
        let ownerUUID = resolved(named)
        guard var record = linksByOwner[ownerUUID]?[linkID] else { return }
        retireContactOperations(ownerUUID: ownerUUID, linkID: linkID)
        contactRevisionsByOwner[ownerUUID, default: [:]][linkID] = UUID()
        record.status = .revoked
        record.revokedAt = revokedAt
        linksByOwner[ownerUUID]?[linkID] = record
    }

    /// Given a bare UUID: everything filed under that name, for every owner key.
    public func clear(ownerUUID named: String) {
        organizationMachineIdentitiesByOwner[named] = nil
        latestRefByUUID[Self.plainUUID(named)] = nil
        boundKeyByUUID[Self.plainUUID(named)] = nil
        let filed = Set(linksByOwner.keys).union(ownerKeysByOwner.keys).union(statusByOwner.keys)
        for ownerUUID in filed where ownerUUID == named || (named.contains("#") == false && ownerUUID.hasPrefix(named + "#")) {
            retireContactOperations(ownerUUID: ownerUUID)
            linksByOwner[ownerUUID] = nil
            verifiedGenesisByOwner[ownerUUID] = nil
            ownerKeysByOwner[ownerUUID] = nil
            statusByOwner[ownerUUID] = nil
        }
    }

    /// Match the COMPLETE record already selected by the authenticated caller,
    /// including key, scope and binding. A UUID-only request cannot substitute
    /// an arbitrary current record. This observation itself grants no access.
    /// Capture FIRST after legitimate cold recovery AND revalidation of the
    /// original authenticated evidence/key/home/install/request binding by its
    /// owner. After this capture retain it; a stale attach cannot be recovered
    /// by recapturing a new revision on the same operation.
    public func contactOperationRevision(ownerUUID named: String,
        matching expectedRecord: IdentityLinkRecord) -> IdentityLinkContactRevision? {
        let ownerUUID = resolved(named)
        guard expectedRecord.status == .active,
              linksByOwner[ownerUUID]?[expectedRecord.linkID] == expectedRecord,
              let generation = contactRevisionsByOwner[ownerUUID]?[expectedRecord.linkID] else { return nil }
        return IdentityLinkContactRevision(ownerUUID: ownerUUID, record: expectedRecord,
            registryID: contactRegistryID, generation: generation)
    }

    /// Conditional attach of the ORIGINAL operation instance. No await occurs
    /// between revision validation and insertion. A stale/foreign revision
    /// retires only the supplied operation and returns nil; callers must abort
    /// partial multi-owner admission and detach its earlier registrations.
    /// Capacity refusal also retires only the supplied operation (terminal).
    /// Expired registrations consume capacity until exact detach or mutation;
    /// the admitting owner must clean up terminal/cancelled/failed operations.
    public func attachContactOperation(_ lease: ContactOperationLease,
        to revision: IdentityLinkContactRevision) -> IdentityLinkContactAttachment? {
        let owner = revision.ownerUUID, link = revision.record.linkID
        guard revision.registryID == contactRegistryID, revision.record.status == .active,
              contactRevisionsByOwner[owner]?[link] == revision.generation,
              linksByOwner[owner]?[link] == revision.record else {
            lease.retire(.linkChanged)
            return nil
        }
        do {
            let result = try lease.withCurrent { () -> IdentityLinkContactAttachment? in
                let instance = ObjectIdentifier(lease)
                if let existing = contactOperationsByOwner[owner]?[link]?[instance] {
                    return existing.attachment
                }
                guard contactRegistrationCount < Self.maximumContactRegistrations,
                      (contactOperationsByOwner[owner]?[link]?.count ?? 0) < Self.maximumContactOperationsPerLink else {
                    return nil
                }
                let attachment = IdentityLinkContactAttachment(registryID: contactRegistryID,
                    ownerUUID: owner, linkID: link, generation: revision.generation, registrationID: UUID())
                contactOperationsByOwner[owner, default: [:]][link, default: [:]][instance] =
                    ContactRegistration(lease: lease, attachment: attachment)
                contactRegistrationCount += 1
                return attachment
            }
            // Outside withCurrent: retire never reenters the lease lock.
            guard let result else { lease.retire(.terminal); return nil }
            return result
        } catch is CancellationError {
            lease.retire(.cancelled)
            return nil
        } catch {
            lease.retire(.linkChanged)
            return nil
        }
    }

    /// Finish an exact attachment. Retire before detaching so the original
    /// operation cannot continue outside this owner's retirement coverage.
    /// Stale handles or another lease instance cannot detach/retire a successor.
    @discardableResult
    public func detachContactOperation(_ lease: ContactOperationLease,
        attachment: IdentityLinkContactAttachment) -> Bool {
        let owner = attachment.ownerUUID, link = attachment.linkID
        let instance = ObjectIdentifier(lease)
        guard attachment.registryID == contactRegistryID,
              contactRevisionsByOwner[owner]?[link] == attachment.generation,
              let existing = contactOperationsByOwner[owner]?[link]?[instance],
              existing.lease === lease, existing.attachment == attachment else { return false }
        lease.retire(.terminal)
        contactOperationsByOwner[owner]?[link]?[instance] = nil
        contactRegistrationCount -= 1
        if contactOperationsByOwner[owner]?[link]?.isEmpty == true { contactOperationsByOwner[owner]?[link] = nil }
        if contactOperationsByOwner[owner]?.isEmpty == true { contactOperationsByOwner[owner] = nil }
        return true
    }

    /// Called only in the existing registry's synchronous actor mutation turn,
    /// BEFORE replacement authority is published. No arbitrary observer callback
    /// or Task is invoked. Lock order: registry actor -> operation lease; final
    /// signer is lease -> context -> synchronous crypto and must not reenter an
    /// authority owner. An already admitted private call can finish first.
    private func retireContactOperations(ownerUUID: String, linkID: String? = nil) {
        let registrations: [ContactRegistration]
        if let linkID {
            registrations = Array((contactOperationsByOwner[ownerUUID]?[linkID] ?? [:]).values)
            contactOperationsByOwner[ownerUUID]?[linkID] = nil
            contactRevisionsByOwner[ownerUUID]?[linkID] = nil
            if contactOperationsByOwner[ownerUUID]?.isEmpty == true { contactOperationsByOwner[ownerUUID] = nil }
        } else {
            registrations = (contactOperationsByOwner.removeValue(forKey: ownerUUID) ?? [:]).values.flatMap { $0.values }
            contactRevisionsByOwner[ownerUUID] = nil
        }
        contactRegistrationCount -= registrations.count
        for registration in registrations { registration.lease.retire(.linkChanged) }
    }

    /// Aktive innmeldingslenker. Verifisert genesis-eierskap er ikke en innmelding,
    /// men forblir tilgjengelig for autorisasjon gjennom `sameEntityLink`.
    public func activeLinks(ownerUUID named: String) -> [IdentityLinkRecord] {
        exactActiveLinks(ownerUUID: resolved(named))
    }

    private func exactActiveLinks(ownerUUID: String) -> [IdentityLinkRecord] {
        let genesis = verifiedGenesisByOwner[ownerUUID]
        return (linksByOwner[ownerUUID] ?? [:]).values
            .filter { $0.status == .active && $0.isCurrent(at: clock()) && $0 != genesis }
            .sorted { $0.linkedAt < $1.linkedAt }
    }

    /// Feiler lukket: status må være aktiv, UUID *og* signeringsnøkkel må matche den lenkede
    /// identiteten, scopet må gi «samme entitet», og domenet må stå eksplisitt i `approvedDomains`.
    /// Resolveren må i tillegg la requesteren bevise kontroll over nøkkelen (`checkIdentityOrigin`).
    public func sameEntityLink(
        ownerUUID: String,
        requesterUUID: String,
        requesterSigningKey: Data?,
        domain: String,
        now: Date? = nil
    ) -> IdentityLinkRecord? {
        exactSameEntityLink(
            ownerUUID: resolved(ownerUUID), requesterUUID: requesterUUID,
            requesterSigningKey: requesterSigningKey, domain: domain, now: now)
    }

    private func exactSameEntityLink(
        ownerUUID: String,
        requesterUUID: String,
        requesterSigningKey: Data?,
        domain: String,
        now: Date? = nil
    ) -> IdentityLinkRecord? {
        let now = now ?? clock()
        guard let links = linksByOwner[ownerUUID], let signingKey = requesterSigningKey, !signingKey.isEmpty else {
            return nil
        }
        if let machines = organizationMachineIdentitiesByOwner[Self.plainUUID(ownerUUID)], machines.contains(requesterUUID) == false {
            return nil
        }
        for record in links.values where record.status == .active && record.isCurrent(at: now) {
            guard record.linkedIdentity.uuid == requesterUUID,
                  record.linkedIdentity.publicKey == signingKey,
                  IdentityLinkScope.grantsSameEntity(record.approvedScopes),
                  record.approvedDomains.contains(domain),
                  // purpose://candidate.entitetsdata.authorization-resolves-entity:
                  // pairwise and blinded bindings prove membership to *others*;
                  // only a link bound to the local anchor opens the entity itself.
                  record.entityBinding.mode == .localEntityAnchor,
                  // purpose://candidate.entitetsutvidelse.status-list
                  exactStanding(of: record, ownerUUID: ownerUUID, now: now).usable else {
                continue
            }
            return record
        }
        return nil
    }

    /// One whole key of an entity on this host: the bound owner key, or a
    /// link that `sameEntityLink` accepts. The descriptor is the trusted key
    /// the caller must make the presenter prove.
    private func wholeKey(
        ownerUUID: String, uuid: String, signingKey: Data, domain: String
    ) -> (link: IdentityLinkRecord?, descriptor: IdentityPublicKeyDescriptor)? {
        if let ownerKey = ownerKey(of: ownerUUID), ownerKey.uuid == uuid, ownerKey.publicKey == signingKey {
            return (nil, ownerKey)
        }
        if let record = exactSameEntityLink(ownerUUID: ownerUUID, requesterUUID: uuid, requesterSigningKey: signingKey, domain: domain) {
            return (record, record.linkedIdentity)
        }
        return nil
    }

    /// purpose://candidate.entitetsutvidelse.linked-key-under-agreement:
    /// are `requester` and `subject` two whole keys of one entity on this
    /// host, in this domain? Fails closed like `sameEntityLink`: active links
    /// only, same-entity scope, the domain in the link, bound to the local
    /// anchor. Organizations are left out: a person or a machine never
    /// inherits an organization's agreements this way. This observation grants
    /// nothing by itself: the caller must make the requester prove
    /// `requesterKey`, and must still find a valid contract for `subject`.
    public func sameEntityMatch(
        requesterUUID: String, requesterSigningKey: Data?,
        subjectUUID: String, subjectSigningKey: Data?,
        domain: String
    ) -> IdentityLinkSameEntityMatch? {
        guard let requesterKey = requesterSigningKey, requesterKey.isEmpty == false,
              let subjectKey = subjectSigningKey, subjectKey.isEmpty == false,
              (requesterUUID == subjectUUID && requesterKey == subjectKey) == false else {
            return nil
        }
        for ownerUUID in linksByOwner.keys.sorted() where organizationMachineIdentitiesByOwner[Self.plainUUID(ownerUUID)] == nil {
            guard let requester = wholeKey(ownerUUID: ownerUUID, uuid: requesterUUID, signingKey: requesterKey, domain: domain),
                  let subject = wholeKey(ownerUUID: ownerUUID, uuid: subjectUUID, signingKey: subjectKey, domain: domain) else {
                continue
            }
            return IdentityLinkSameEntityMatch(
                ownerUUID: ownerUUID, requesterKey: requester.descriptor,
                requesterLinkID: requester.link?.linkID, subjectLinkID: subject.link?.linkID
            )
        }
        return nil
    }
}

/// Two whole keys of one entity, as `IdentityLinkRegistry.sameEntityMatch` found them.
public struct IdentityLinkSameEntityMatch: Equatable, Sendable {
    public let ownerUUID: String
    /// The trusted key the requester must prove control of.
    public let requesterKey: IdentityPublicKeyDescriptor
    /// Nil when the key is the owner key itself.
    public let requesterLinkID: String?
    public let subjectLinkID: String?

    /// For the decision text: which link the decision built on.
    public var linkDescription: String {
        switch (requesterLinkID, subjectLinkID) {
        case let (requester?, subject?): return "links \(requester) and \(subject)"
        case let (requester?, nil): return "link \(requester)"
        case let (nil, subject?): return "link \(subject)"
        case (nil, nil): return "the owner key"
        }
    }
}
