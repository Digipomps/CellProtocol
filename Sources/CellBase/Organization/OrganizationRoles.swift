// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.informasjonssystemer-gruppeentitet.roles
// purpose://candidate.informasjonssystemer-gruppeentitet.revoke
// purpose://candidate.informasjonssystemer-gruppeentitet.status-offline
//
// An organization gives roles as verifiable credentials signed by its own key
// (the vault's custodian key), never by an owner's personal key. Every field
// that decides access (role, cohort, validUntil) lives in credentialSubject,
// which the proof covers. Revocation is a signed status list that the node
// mirrors; a check reads the mirror and never calls the organization. A mirror
// that is missing or too old gives `unknown`, which fails closed.

public enum OrganizationRoleCredential {
    /// Generic type carried by every organization role credential.
    public static let genericType = "OrganizationRoleCredential"

    public enum Field {
        public static let organization = "organization"
        public static let role = "role"
        public static let cohort = "cohort"
        public static let validUntil = "validUntil"
        public static let policyHash = "policyHash"
        /// Only on membership credentials: how the group admitted the member.
        public static let admittedVia = "admittedVia"
    }

    // purpose://candidate.medlemsbevis-gruppe.credential
    //
    // A membership credential is a role credential whose role is the policy's
    // `memberRoleID`, with the field `admittedVia`. Only membership
    // credentials carry `admittedVia`, so an Agreement condition on
    // `credentialSubject.admittedVia` can only be met by a member. The
    // credential never carries the national-ID pseudonym. The member role is
    // an id that means nothing; no code knows it by a word
    // (purpose://candidate.informasjonssystemer-gruppeentitet.role-node).

    /// How a member was admitted. The value is what the credential carries.
    public enum AdmissionRoute: String, Codable, CaseIterable, Sendable {
        /// A moderator (or the owners) judged the request. No uniqueness check.
        case moderator = "moderator"
        /// The member proved a Norwegian national identity number (fødselsnummer
        /// or D-nummer) through an eID the group trusts; one membership per number.
        case nationalIDNorway = "national-id:NO"

        // What a person is shown for a route is a label CellBase ships
        // (`admitted-via.<value>` in group-labels.v1.json), put in only when
        // a summary is shown.
    }

    public enum CredentialError: Error, Equatable, Sendable {
        /// `admittedVia` belongs to membership credentials only, and every
        /// membership credential has one.
        case admittedViaOnlyOnMembership
    }

    /// The unsigned credential the owners approve. Its hash is the proposal's
    /// payload hash; the vault signs exactly this.
    ///
    /// `memberRoleID` is the policy's: a credential carries `admittedVia`
    /// exactly when its role is that id. Without a member role nothing can
    /// carry `admittedVia`.
    public static func unsigned(
        organizationAnchorID: String,
        credentialType: String,
        custodian: IdentityPublicKeyDescriptor,
        subject: IdentityPublicKeyDescriptor,
        role: String,
        cohort: String?,
        validUntil: String,
        policyHash: Data,
        issuedAt: Date,
        memberRoleID: String?,
        admittedVia: AdmissionRoute? = nil
    ) throws -> VCClaim {
        guard (memberRoleID != nil && role == memberRoleID) == (admittedVia != nil) else {
            throw CredentialError.admittedViaOnlyOnMembership
        }
        let issuer = IdentityLinkProtocolService.identity(from: custodian)
        let holder = IdentityLinkProtocolService.identity(from: subject)
        var subjectObject: Object = [
            Field.organization: .string(organizationAnchorID),
            Field.role: .string(role),
            Field.validUntil: .string(validUntil),
            Field.policyHash: .string(policyHash.base64EncodedString()),
        ]
        if let cohort { subjectObject[Field.cohort] = .string(cohort) }
        if let admittedVia { subjectObject[Field.admittedVia] = .string(admittedVia.rawValue) }
        var claim = VCClaim(issuerIdentity: issuer, subjectIdentity: holder, credentialSubject: subjectObject)
        claim.type = ["VerifiableCredential", genericType, credentialType]
        // Whole seconds: the wire format is RFC 3339 without fractions, so the
        // hash the owners approve must survive an encode/decode round trip.
        claim.issuanceDate = Date(timeIntervalSince1970: issuedAt.timeIntervalSince1970.rounded(.down))
        return claim
    }

    public static func payloadHash(of claim: VCClaim) throws -> Data {
        OrganizationHashing.sha256(try claim.canonicalUnsignedClaimData())
    }

    /// What the owner approves, derived only from the credential: a
    /// language-neutral code with the credential's ids
    /// (`OrganizationSummary.Code.roleIssue`). A missing field is "?" so a
    /// malformed credential still gives a summary that differs from a
    /// well-formed one.
    public static func summary(of claim: VCClaim, displayName: String) -> String {
        let subject = claim.credentialSubject
        return summary(
            holder: subject["id"].flatMap(stringValue) ?? "?",
            role: subject[Field.role].flatMap(stringValue) ?? "?",
            validUntil: subject[Field.validUntil].flatMap(stringValue) ?? "?",
            cohort: subject[Field.cohort].flatMap(stringValue),
            admittedVia: subject[Field.admittedVia].flatMap(stringValue),
            displayName: displayName)
    }

    /// The summary of a credential with these fields, so it is known before
    /// the credential is built: what `summary(of:displayName:)` gives.
    public static func summary(
        holder: String, role: String, validUntil: String, cohort: String?, admittedVia: String?, displayName: String
    ) -> String {
        var args: [String: OrganizationSummary.Argument] = [
            "group": .text(displayName),
            "holder": .text(holder),
            "role": .text(role),
            "validUntil": .text(validUntil),
        ]
        if let cohort { args["cohort"] = .text(cohort) }
        if let admittedVia { args["admittedVia"] = .text(admittedVia) }
        return OrganizationSummary(code: .roleIssue, args: args).encoded()
    }

    /// The role a credential carries, if any.
    public static func role(of claim: VCClaim) -> String? {
        claim.credentialSubject[Field.role].flatMap(stringValue)
    }

    /// True for a credential whose role is `memberRoleID`. False when the
    /// policy names no member role.
    public static func isMembership(_ claim: VCClaim, memberRoleID: String?) -> Bool {
        guard let memberRoleID, let role = role(of: claim) else { return false }
        return role == memberRoleID
    }

    /// The credential's subject (its holder) as the identity string the
    /// credential carries.
    public static func subjectID(of claim: VCClaim) -> String? {
        claim.credentialSubject["id"].flatMap(stringValue)
    }

    static func stringValue(_ value: ValueType) -> String? {
        if case let .string(text) = value { return text }
        return nil
    }
}

/// A signed list of revoked credential ids. Each new list has a higher sequence.
public struct OrganizationRoleStatusList: Codable, Equatable, Sendable, CanonicalPayloadSignable {
    public var version: Int
    public var organizationAnchorID: String
    /// did:key of the custodian key that signs the organization's credentials.
    public var issuerDID: String
    public var sequence: Int
    public var issuedAt: String
    public var revokedCredentialIDs: [String]
    public var signature: Data?

    public init(
        version: Int = 1,
        organizationAnchorID: String,
        issuerDID: String,
        sequence: Int,
        issuedAt: String,
        revokedCredentialIDs: [String],
        signature: Data? = nil
    ) {
        self.version = version
        self.organizationAnchorID = organizationAnchorID
        self.issuerDID = issuerDID
        self.sequence = sequence
        self.issuedAt = issuedAt
        self.revokedCredentialIDs = Array(Set(revokedCredentialIDs)).sorted()
        self.signature = signature
    }

    public func canonicalPayloadData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: self, excludingTopLevelKeys: ["signature"])
    }

    public func payloadHash() throws -> Data {
        OrganizationHashing.sha256(try canonicalPayloadData())
    }

    public func signatureIsValid() -> Bool {
        guard let signature,
              let payload = try? canonicalPayloadData(),
              let material = try? DIDKeyParser.extractPublicKeyAndDID(from: issuerDID) else {
            return false
        }
        let algorithm: CurveAlgorithm
        switch material.curveType {
        case .Curve25519: algorithm = .EdDSA
        case .P256: algorithm = .ECDSA
        case .secp256k1: return false
        }
        return IdentityPublicKeySignatureVerifier.verify(
            signature: signature,
            messageData: payload,
            descriptor: IdentityPublicKeyDescriptor(uuid: issuerDID, publicKey: material.publicKey,
                                                    algorithm: algorithm, curveType: material.curveType)
        )
    }

    /// What the owner approves when a revocation is proposed: a
    /// language-neutral code with the ids it revokes
    /// (`OrganizationSummary.Code.roleRevoke`).
    public func summary(displayName: String, newlyRevoked: [String]) -> String {
        OrganizationSummary(code: .roleRevoke, args: [
            "group": .text(displayName),
            "count": .text(String(newlyRevoked.count)),
            "credentials": .list(newlyRevoked.sorted()),
            "sequence": .text(String(sequence)),
        ]).encoded()
    }
}

public enum CredentialStatusDecision: String, Equatable, Sendable {
    case valid
    case revoked
    /// No mirror, or the mirror is older than the allowed age. Fails closed.
    case unknown
}

public enum CredentialStatusMirrorError: Error, Equatable, Sendable {
    case signatureInvalid
    case sequenceNotNewer(current: Int, offered: Int)
    case issuerMismatch
    /// The list is older than the highest sequence this node has ever accepted
    /// for the issuer. Raised also when no mirror is held, e.g. after a restart.
    case sequenceBelowHighWaterMark(mark: Int, offered: Int)
    /// No mirror is held and the list has the sequence of the high-water mark,
    /// but it is not the list the mark was set by: a second list signed at the
    /// same sequence, or the mark carries no payload hash to recognise it by.
    case notTheListAtHighWaterMark(sequence: Int)
}

/// The highest status list a node has accepted for one issuer: its sequence
/// and the hash of its canonical payload. The hash lets a restarted node take
/// back exactly that list and refuse another one signed at the same sequence.
public struct CredentialStatusHighWaterMark: Codable, Equatable, Sendable {
    public var sequence: Int
    /// `OrganizationRoleStatusList.payloadHash()` of the accepted list. Nil when
    /// only the sequence is known; then only a strictly newer list is accepted.
    public var payloadHash: Data?

    public init(sequence: Int, payloadHash: Data? = nil) {
        self.sequence = sequence
        self.payloadHash = payloadHash
    }
}

/// What the mirror knows about one credential, for a consumer that must check
/// right before a write. `decision` is the same value `status()` returns; the
/// other fields describe the mirrored list and are nil when no mirror is held.
public struct CredentialStatusDetail: Equatable, Sendable {
    public var decision: CredentialStatusDecision
    /// Sequence of the mirrored list.
    public var sequence: Int?
    /// When the mirror last accepted or was refreshed with that list.
    public var refreshedAt: Date?
    /// `now - refreshedAt` at the time of the lookup, in seconds.
    public var age: TimeInterval?
    /// `organizationAnchorID` of the mirrored list.
    public var organizationAnchorID: String?

    public init(
        decision: CredentialStatusDecision,
        sequence: Int? = nil,
        refreshedAt: Date? = nil,
        age: TimeInterval? = nil,
        organizationAnchorID: String? = nil
    ) {
        self.decision = decision
        self.sequence = sequence
        self.refreshedAt = refreshedAt
        self.age = age
        self.organizationAnchorID = organizationAnchorID
    }
}

/// The node's mirror of each issuer's latest status list. Checks are local.
public actor CredentialStatusRegistry {
    public static let shared = CredentialStatusRegistry()
    /// Ten minutes (PDD formål status-offline; Kjetil har ikke satt annen grense).
    public static let defaultMaximumAge: TimeInterval = 600

    private struct Mirror {
        var list: OrganizationRoleStatusList
        var refreshedAt: Date
    }

    /// The mirrors, behind a lock as well as on the registry. Every change
    /// to them takes the lock on the registry; `withFencedStatusDetail` takes
    /// it from wherever its caller runs, so a write in the caller's own
    /// isolation can hold off every change for as long as it runs.
    private final class FencedMirrors: @unchecked Sendable {
        private let lock = NSRecursiveLock()
        private var held: [String: Mirror] = [:]

        func read<T>(_ body: ([String: Mirror]) throws -> T) rethrows -> T {
            lock.lock()
            defer { lock.unlock() }
            return try body(held)
        }

        func change(_ body: (inout [String: Mirror]) -> Void) {
            lock.lock()
            defer { lock.unlock() }
            body(&held)
        }
    }
    private nonisolated let fenced = FencedMirrors()
    private var mirrors: [String: Mirror] {
        fenced.read { $0 }
    }
    /// Highest list ever accepted per issuer DID. Outlives the mirror when
    /// the host saves it and restores it at construction.
    private var marks: [String: CredentialStatusHighWaterMark] = [:]
    private var saver: (@Sendable ([String: CredentialStatusHighWaterMark]) throws -> Void)?

    public init() {}

    /// Accepts a newer signed list, or refreshes the mirror time when the same
    /// list is offered again (the organization's "still current" heartbeat).
    ///
    /// The issuer's high-water mark holds mirror or not: a list below it is
    /// refused, and without a mirror a list at the mark's sequence is accepted
    /// only when its payload hash is the one the mark recorded.
    ///
    /// When a list raises the mark and a saver is set, the saver runs first; if
    /// it throws, the list is not installed and the error is rethrown.
    public func accept(_ list: OrganizationRoleStatusList, now: Date = Date()) throws {
        guard list.signatureIsValid() else { throw CredentialStatusMirrorError.signatureInvalid }
        let mark = marks[list.issuerDID]
        if let current = mirrors[list.issuerDID] {
            // A held mirror is never below its mark: accept sets both together
            // and restoring a higher mark drops the mirror.
            if current.list == list {
                fenced.change { $0[list.issuerDID]?.refreshedAt = now }
                return
            }
            guard list.sequence > current.list.sequence else {
                throw CredentialStatusMirrorError.sequenceNotNewer(current: current.list.sequence, offered: list.sequence)
            }
        }
        let payloadHash = try list.payloadHash()
        if let mark {
            if list.sequence < mark.sequence {
                throw CredentialStatusMirrorError.sequenceBelowHighWaterMark(mark: mark.sequence, offered: list.sequence)
            }
            if list.sequence == mark.sequence, mark.payloadHash != payloadHash {
                throw CredentialStatusMirrorError.notTheListAtHighWaterMark(sequence: list.sequence)
            }
        }
        let accepted = CredentialStatusHighWaterMark(sequence: list.sequence, payloadHash: payloadHash)
        if accepted != mark, let saver {
            var next = marks
            next[list.issuerDID] = accepted
            try saver(next)
        }
        fenced.change { $0[list.issuerDID] = Mirror(list: list, refreshedAt: now) }
        marks[list.issuerDID] = accepted
    }

    /// Highest accepted sequence per issuer DID. This form drops the payload
    /// hash; a host that saves marks should save `highWaterMarkRecords()`.
    public func highWaterMarks() -> [String: Int] {
        marks.mapValues(\.sequence)
    }

    /// Restores marks that hold only a sequence. With such a mark and no
    /// mirror the node cannot recognise the list it had, so the issuer reads
    /// `unknown` until a list strictly above the mark arrives. Rules otherwise
    /// as for `restoreHighWaterMarkRecords(_:)`.
    public func restoreHighWaterMarks(_ restored: [String: Int]) {
        restoreHighWaterMarkRecords(restored.mapValues { CredentialStatusHighWaterMark(sequence: $0) })
    }

    /// Highest accepted list per issuer DID, with its payload hash. The host
    /// saves this and hands it back through `restoreHighWaterMarkRecords(_:)`
    /// at construction, before anything can offer a list.
    public func highWaterMarkRecords() -> [String: CredentialStatusHighWaterMark] {
        marks
    }

    /// Restores saved marks. A mark is only ever raised, never lowered. A held
    /// mirror that is below a restored mark is dropped, so its issuer reads as
    /// `unknown` until the list at the mark (same payload hash) or a newer one
    /// arrives. At an equal sequence the mark already held is kept; a restored
    /// hash only fills in a missing one.
    public func restoreHighWaterMarkRecords(_ restored: [String: CredentialStatusHighWaterMark]) {
        for (issuerDID, record) in restored {
            guard let held = marks[issuerDID] else {
                marks[issuerDID] = record
                continue
            }
            if record.sequence > held.sequence {
                marks[issuerDID] = record
                // The mirror was at or below the old mark, so it is below the new one.
                fenced.change { $0[issuerDID] = nil }
            } else if record.sequence == held.sequence, held.payloadHash == nil {
                marks[issuerDID] = record
            }
        }
    }

    /// Sets what makes a raised mark durable. It is called inside `accept`,
    /// with all marks as they will be, before the new list is installed and
    /// served; throwing refuses the list. It is not called for a heartbeat or
    /// by a restore. It runs on the registry, so it must not call back into it.
    public func setHighWaterMarkSaver(_ saver: (@Sendable ([String: CredentialStatusHighWaterMark]) throws -> Void)?) {
        self.saver = saver
    }

    public func hasMirror(issuerDID: String) -> Bool {
        mirrors[issuerDID] != nil
    }

    public func status(
        issuerDID: String,
        credentialID: String,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) -> CredentialStatusDecision {
        statusDetail(issuerDID: issuerDID, credentialID: credentialID, now: now, maximumAge: maximumAge).decision
    }

    /// Same decision as `status()`, with the facts of the mirrored list. Fails
    /// closed the same way: `unknown` without a mirror or when it is too old.
    /// A too-old mirror still reports its sequence, time and anchor.
    public func statusDetail(
        issuerDID: String,
        credentialID: String,
        now: Date = Date(),
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge
    ) -> CredentialStatusDetail {
        fenced.read {
            Self.detail(of: $0[issuerDID], credentialID: credentialID, now: now, maximumAge: maximumAge)
        }
    }

    private static func detail(
        of mirror: Mirror?,
        credentialID: String,
        now: Date,
        maximumAge: TimeInterval
    ) -> CredentialStatusDetail {
        guard let mirror else { return CredentialStatusDetail(decision: .unknown) }
        let age = now.timeIntervalSince(mirror.refreshedAt)
        let decision: CredentialStatusDecision
        if age <= maximumAge {
            decision = mirror.list.revokedCredentialIDs.contains(credentialID) ? .revoked : .valid
        } else {
            decision = .unknown
        }
        return CredentialStatusDetail(
            decision: decision,
            sequence: mirror.list.sequence,
            refreshedAt: mirror.refreshedAt,
            age: age,
            organizationAnchorID: mirror.list.organizationAnchorID
        )
    }

    /// Looks the credential up as `statusDetail` does and runs `body` with
    /// the answer, on the registry, before anything else the registry does.
    ///
    /// This is the fence a consumer needs right before a write that relies
    /// on a credential: no list can be accepted, and so no revocation can
    /// land, between the lookup and the end of `body`. `body` is synchronous
    /// and should be short; it cannot call back into the registry. When it
    /// throws, the error is rethrown and nothing else changes.
    ///
    /// - Parameter now: The instant of the lookup. Nil takes the clock
    ///   inside the fence, so the age is the age at the write.
    public func withStatusDetail<T: Sendable>(
        issuerDID: String,
        credentialID: String,
        now: Date? = nil,
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge,
        _ body: @Sendable (CredentialStatusDetail, Date) throws -> T
    ) rethrows -> T {
        try withFencedStatusDetail(
            issuerDID: issuerDID, credentialID: credentialID, now: now, maximumAge: maximumAge, body)
    }

    /// The same fence, run where the caller runs: `body` runs synchronously
    /// in the caller's own isolation (an actor's, a cell's), so it can change
    /// the caller's state, and no list is accepted, refreshed or dropped
    /// from the lookup to the end of `body`. A list that arrives meanwhile
    /// waits, on the registry, until `body` returns.
    ///
    /// `body` must be short and must not wait for anything: every change
    /// to every mirror of the registry waits for it. A lookup on the same
    /// registry inside it is allowed.
    ///
    /// - Parameter now: The instant of the lookup. Nil takes the clock
    ///   inside the fence, so the age is the age at the write.
    public nonisolated func withFencedStatusDetail<T>(
        issuerDID: String,
        credentialID: String,
        now: Date? = nil,
        maximumAge: TimeInterval = CredentialStatusRegistry.defaultMaximumAge,
        _ body: (CredentialStatusDetail, Date) throws -> T
    ) rethrows -> T {
        try fenced.read { held in
            let instant = now ?? Date()
            let detail = Self.detail(
                of: held[issuerDID], credentialID: credentialID, now: instant, maximumAge: maximumAge)
            return try body(detail, instant)
        }
    }

    /// Drops mirrors and marks. A saver that was set stays set.
    public func clear() {
        fenced.change { $0.removeAll() }
        marks.removeAll()
    }
}
