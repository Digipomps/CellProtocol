// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import HavenCoreSchemas
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// A group definition says which group a node carries: who founds it, which
// key the vault signs with, which identity owns the cells, what the cells are
// called and how the group words its sentences. It holds public keys only.
// The seal hash a stored vault snapshot must match is derived from the
// definition and from nothing else, so nothing in cell storage or in the
// identity vault decides what to expect.

/// One role a group gives. The id means nothing (`GroupIdentifier`); the
/// labels, one per language in the form of `Term.labels`, are only for
/// recognising it. They are group state outside the policy hash, so a new
/// translation changes no decision and no hash a decision rests on.
/// (Iteration 6, localized-labels.)
public struct GroupRole: Codable, Equatable, Sendable {
    public var id: String
    /// Language tag (`nb-NO`, `en-US`) to label.
    public var labels: [String: String]

    public init(id: String, labels: [String: String]) {
        self.id = id
        self.labels = labels
    }
}

/// The roles a group gives. A closed catalogue guards against typing
/// mistakes; issuing any role still needs the owners' quorum.
///
/// Wire: `{"mode":"closed","roles":[{"id":..,"labels":{"nb-NO":..}}]}` or
/// `{"mode":"open"}`.
public enum GroupRoleCatalogue: Equatable, Sendable, Codable {
    case closed([GroupRole])
    case open

    public static let maximumRoles = 64
    /// Lengths are in Unicode scalars (code points), here and for every
    /// other limit of a group's texts.
    public static let maximumIDLength = GroupIdentifier.length
    public static let maximumLabelLength = 120
    /// Languages one role may be labelled in.
    public static let maximumLabelsPerRole = 16

    private enum CodingKeys: String, CodingKey {
        case mode
        case roles
    }

    private enum Mode: String, Codable {
        case closed
        case open
    }

    /// True when a role with this id may be proposed under the catalogue.
    public func allows(_ roleID: String) -> Bool {
        switch self {
        case .open:
            return GroupRoleCatalogue.isValidRoleID(roleID)
        case .closed(let roles):
            return roles.contains { $0.id == roleID }
        }
    }

    /// The role with this id, when the catalogue is closed and lists it.
    public func role(_ roleID: String) -> GroupRole? {
        guard case .closed(let roles) = self else { return nil }
        return roles.first { $0.id == roleID }
    }

    /// A role id is a `GroupIdentifier`, checked as given: nothing is
    /// trimmed first.
    public static func isValidRoleID(_ id: String) -> Bool {
        GroupIdentifier.isValid(id)
    }

    /// Every id is well formed and used once; every role has at least one
    /// label, each under a well-formed language tag and one that can be
    /// shown; and no two roles are shown with the same label in any
    /// language, compared as display names are (`GroupNameFolding`).
    ///
    /// Labels are shown through `LocalizationDefaults.resolveText`, so
    /// uniqueness is checked on what is shown, not on the raw keys: for
    /// every language a reader can ask for that makes a difference (each
    /// label key, its base language, and a language no role has), every
    /// role's resolved label must differ from every other's. Every label is
    /// checked before any two are compared, and keys are read sorted, so the
    /// refusal is the same on every run and in every runtime.
    public func validate() throws {
        guard case .closed(let roles) = self else { return }
        guard roles.count <= Self.maximumRoles else { throw GroupDefinitionError.invalidRoleCatalogue }
        var seen = Set<String>()
        var locales = Set<String>()
        for role in roles {
            guard Self.isValidRoleID(role.id),
                  seen.insert(role.id).inserted,
                  role.labels.isEmpty == false,
                  role.labels.count <= Self.maximumLabelsPerRole else {
                throw GroupDefinitionError.invalidRoleCatalogue
            }
            for locale in role.labels.keys.sorted() {
                let label = role.labels[locale] ?? ""
                guard GroupLabelLocale.isValid(locale),
                      label == label.trimmingCharacters(in: .whitespacesAndNewlines),
                      label.isEmpty == false,
                      GroupNameRules.length(label) <= Self.maximumLabelLength,
                      GroupNameRules.hasUnprintableInDisplayText(label) == false,
                      GroupNameFolding.fold(label).isEmpty == false else {
                    throw GroupDefinitionError.invalidRoleCatalogue
                }
                locales.insert(locale)
                if let base = locale.split(separator: "-").first {
                    locales.insert(String(base))
                }
            }
        }
        // nil: a language no role has, shown through the fallback order.
        let requested: [String?] = [nil] + locales.sorted().map { Optional($0) }
        for locale in requested {
            var shown = Set<String>()
            for role in roles {
                guard let resolved = LocalizationDefaults.resolveText(values: role.labels, requestedLocale: locale) else {
                    throw GroupDefinitionError.invalidRoleCatalogue
                }
                guard shown.insert(GroupNameFolding.fold(resolved.value)).inserted else {
                    throw GroupDefinitionError.duplicateRoleLabel
                }
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        switch try container.decode(Mode.self, forKey: .mode) {
        case .open:
            guard container.contains(.roles) == false else {
                throw Swift.DecodingError.dataCorruptedError(
                    forKey: .roles, in: container, debugDescription: "an open catalogue lists no roles")
            }
            self = .open
        case .closed:
            self = .closed(try container.decode([GroupRole].self, forKey: .roles))
        }
        do {
            try validate()
        } catch let error as GroupDefinitionError {
            throw Swift.DecodingError.dataCorruptedError(
                forKey: .roles, in: container, debugDescription: error.reasonCode)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .open:
            try container.encode(Mode.open, forKey: .mode)
        case .closed(let roles):
            try container.encode(Mode.closed, forKey: .mode)
            try container.encode(roles, forKey: .roles)
        }
    }
}

/// Where the group key must be held. A definition always says it: a file
/// that leaves it out is refused, not read as either value.
public enum KeyCustodyRequirement: String, Sendable, Codable {
    case nonExportableRequired
    case softwareTestKeyAllowed
}

/// What says that this is the group, and whether it may still be founded.
public enum GroupTrustAnchor: Equatable, Sendable {
    /// The definition came from the start-time files. Genesis is open until
    /// the stated time; nil means closed.
    case pinned(genesisOpenUntil: String?)
    /// Declared or created at runtime; the node ledger decides.
    case nodeLedger
}

/// One identity a group needs in the host's identity vault.
public struct GroupIdentityContext: Equatable, Sendable {
    public enum Role: String, Sendable {
        case cellOwner
        case custodian
    }

    public let anchor: GroupAnchor
    /// The identity context the identity is looked up by.
    public let context: String
    public let role: Role
    /// The public key the identity must have.
    public let key: IdentityPublicKeyDescriptor

    public init(anchor: GroupAnchor, context: String, role: Role, key: IdentityPublicKeyDescriptor) {
        self.anchor = anchor
        self.context = context
        self.role = role
        self.key = key
    }
}

/// Why a definition was refused. Startup fails on every one of them.
public enum GroupDefinitionError: Error, Equatable, Sendable {
    case notAnObject
    /// A key the format does not have, at the top level or one level down.
    /// `operatorKey` lands here: the node owner is never named by a file.
    case unknownKey(String)
    case undecodable
    case invalidAnchor
    case invalidNames(GroupNameError)
    case invalidDisplayName
    case invalidCredentialType
    case invalidDate(field: String)
    case invalidTimeZone
    case invalidPurposePrefix
    case invalidRoleCatalogue
    /// Two roles of a catalogue have the same label in one language.
    case duplicateRoleLabel
    /// `locale` is not a language tag.
    case invalidLocale
    /// `ownerRoleID` is not a `GroupIdentifier`.
    case invalidOwnerRoleID
    case invalidMessages(GroupMessageTableError)
    case invalidKeyDescriptor(field: String)
    case unknownOwnershipTemplate(String)
    /// The founders cannot meet the template's quorum.
    case ownershipTemplateUnmet
    case tooManyFounders
    case duplicateFounder(String)
    case duplicateFounderKey(String)
    case custodianIsCellOwner
    case founderIsGroupIdentity(String)
    case noFounders
    /// A recorded definition carried a genesis window; only a file has one.
    case genesisWindowNotAllowed
    /// A JSON null, anywhere. A key that is left out is absent; null is not
    /// read as absent in one place and as a value in another.
    case nullValue

    public var reasonCode: String {
        switch self {
        case .notAnObject: return "not_an_object"
        case .unknownKey: return "unknown_key"
        case .undecodable: return "undecodable"
        case .invalidAnchor: return "invalid_anchor"
        case .invalidNames: return "invalid_names"
        case .invalidDisplayName: return "invalid_display_name"
        case .invalidCredentialType: return "invalid_credential_type"
        case .invalidDate: return "invalid_date"
        case .invalidTimeZone: return "invalid_time_zone"
        case .invalidPurposePrefix: return "invalid_purpose_prefix"
        case .invalidRoleCatalogue: return "invalid_role_catalogue"
        case .duplicateRoleLabel: return "duplicate_role_label"
        case .invalidLocale: return "invalid_locale"
        case .invalidOwnerRoleID: return "invalid_owner_role_id"
        case .invalidMessages: return "invalid_messages"
        case .invalidKeyDescriptor: return "invalid_key_descriptor"
        case .unknownOwnershipTemplate: return "unknown_ownership_template"
        case .ownershipTemplateUnmet: return "ownership_template_unmet"
        case .tooManyFounders: return "too_many_founders"
        case .duplicateFounder: return "duplicate_founder"
        case .duplicateFounderKey: return "duplicate_founder_key"
        case .custodianIsCellOwner: return "custodian_is_cell_owner"
        case .founderIsGroupIdentity: return "founder_is_group_identity"
        case .noFounders: return "no_founders"
        case .genesisWindowNotAllowed: return "genesis_window_not_allowed"
        case .nullValue: return "null_value"
        }
    }
}

/// What two definitions on one node may not share.
public enum GroupDefinitionConflict: String, Error, Equatable, Sendable {
    case anchor = "duplicate_anchor"
    case cellName = "duplicate_cell_name"
    /// A cell owner key or custodian key of one is a group key of the other.
    case groupKey = "duplicate_group_key"
    /// A founder of one is a cell owner or custodian of the other.
    case founderIsGroupIdentity = "founder_is_group_identity"
    case displayName = "display_name_taken"
}

public struct GroupDefinition: Equatable, Sendable {
    public static let maximumDisplayNameLength = 120
    public static let maximumCredentialTypeLength = 128
    public static let maximumPurposePrefixLength = 200
    public static let maximumFounders = 64
    public static let maximumKeyUUIDLength = 128
    public static let maximumTimeZoneIDLength = 64
    public static let purposeScheme = "purpose://"
    static let hashDomainSeparator = "haven.group.definition.v1\n"

    public let anchor: GroupAnchor
    public let names: GroupNames
    public let displayName: String
    public let credentialType: String
    /// One of `OwnershipAgreement.templates`.
    public let ownershipTemplateID: String
    /// The role the founders hold in policy version 1, and so the policy's
    /// `ownerRoleID`. An id that means nothing (`GroupIdentifier`).
    public let ownerRoleID: String
    /// Fixed ISO 8601 time. Also the initial policy's `validFrom`.
    public let sealedAt: String
    /// Dates are shown, and typed dates are read, in this time zone.
    public let timeZoneID: String
    /// The catalogue the group starts with. After genesis it is group state.
    public let initialRoles: GroupRoleCatalogue
    /// A set payload may name a purpose under this prefix.
    public let purposePrefix: String
    /// May be empty until the founder's descriptor is known. Then nothing can
    /// be created and a stored snapshot cannot be matched.
    public let founders: [IdentityPublicKeyDescriptor]
    /// Public descriptor of the key the vault signs with.
    public let custodianKey: IdentityPublicKeyDescriptor
    /// Public descriptor of the identity that owns both cells.
    public let cellOwnerKey: IdentityPublicKeyDescriptor
    public let keyCustody: KeyCustodyRequirement
    public let messages: GroupMessageTable
    /// The language the group's surfaces speak (a language tag such as
    /// `nb-NO`): role, action and template labels are looked up in it, with
    /// the fallback order of `LocalizationDefaults`. nil is `en-US`, the
    /// language of the table CellBase ships. Outside the definition hash,
    /// like the sentences.
    public let locale: String?
    public let trust: GroupTrustAnchor

    /// The language labels are shown in.
    public var displayLocale: String { locale ?? GroupLabelLocale.neutral }

    /// A definition before it is checked.
    public struct Draft: Equatable, Sendable {
        public var anchor: GroupAnchor
        /// nil gives the names derived from the anchor.
        public var names: GroupNames?
        public var displayName: String
        public var credentialType: String
        public var ownershipTemplateID: String
        public var ownerRoleID: String
        public var sealedAt: String
        public var timeZoneID: String
        public var initialRoles: GroupRoleCatalogue
        public var purposePrefix: String
        public var founders: [IdentityPublicKeyDescriptor]
        public var custodianKey: IdentityPublicKeyDescriptor
        public var cellOwnerKey: IdentityPublicKeyDescriptor
        public var keyCustody: KeyCustodyRequirement
        public var messages: GroupMessageTable
        public var locale: String?
        public var trust: GroupTrustAnchor

        public init(
            anchor: GroupAnchor,
            names: GroupNames? = nil,
            displayName: String,
            credentialType: String,
            ownershipTemplateID: String,
            ownerRoleID: String,
            sealedAt: String,
            timeZoneID: String,
            initialRoles: GroupRoleCatalogue,
            purposePrefix: String,
            founders: [IdentityPublicKeyDescriptor],
            custodianKey: IdentityPublicKeyDescriptor,
            cellOwnerKey: IdentityPublicKeyDescriptor,
            keyCustody: KeyCustodyRequirement,
            messages: GroupMessageTable = .neutralEnglish,
            locale: String? = nil,
            trust: GroupTrustAnchor
        ) {
            self.anchor = anchor
            self.names = names
            self.displayName = displayName
            self.credentialType = credentialType
            self.ownershipTemplateID = ownershipTemplateID
            self.ownerRoleID = ownerRoleID
            self.sealedAt = sealedAt
            self.timeZoneID = timeZoneID
            self.initialRoles = initialRoles
            self.purposePrefix = purposePrefix
            self.founders = founders
            self.custodianKey = custodianKey
            self.cellOwnerKey = cellOwnerKey
            self.keyCustody = keyCustody
            self.messages = messages
            self.locale = locale
            self.trust = trust
        }
    }

    /// The draft this definition was made from.
    public var draft: Draft {
        Draft(
            anchor: anchor, names: names, displayName: displayName, credentialType: credentialType,
            ownershipTemplateID: ownershipTemplateID, ownerRoleID: ownerRoleID, sealedAt: sealedAt, timeZoneID: timeZoneID,
            initialRoles: initialRoles, purposePrefix: purposePrefix, founders: founders,
            custodianKey: custodianKey, cellOwnerKey: cellOwnerKey, keyCustody: keyCustody,
            messages: messages, locale: locale, trust: trust)
    }

    /// One owner is one key, the group key is not the cell owner, neither of
    /// the group's identities is a founder, and every text can be shown.
    public init(validating draft: Draft) throws {
        guard draft.displayName == draft.displayName.trimmingCharacters(in: .whitespacesAndNewlines),
              draft.displayName.isEmpty == false,
              GroupNameRules.length(draft.displayName) <= Self.maximumDisplayNameLength,
              GroupNameRules.hasUnprintableInDisplayText(draft.displayName) == false,
              GroupNameFolding.fold(draft.displayName).isEmpty == false else {
            throw GroupDefinitionError.invalidDisplayName
        }
        guard Self.isToken(draft.credentialType, maximumLength: Self.maximumCredentialTypeLength) else {
            throw GroupDefinitionError.invalidCredentialType
        }
        guard Self.date(draft.sealedAt) != nil else {
            throw GroupDefinitionError.invalidDate(field: FileKey.sealedAt.rawValue)
        }
        if case .pinned(let until?) = draft.trust, Self.date(until) == nil {
            throw GroupDefinitionError.invalidDate(field: FileKey.genesisOpenUntil.rawValue)
        }
        guard Self.isTimeZoneID(draft.timeZoneID), TimeZone(identifier: draft.timeZoneID) != nil else {
            throw GroupDefinitionError.invalidTimeZone
        }
        guard draft.purposePrefix.hasPrefix(Self.purposeScheme),
              GroupNameRules.length(draft.purposePrefix) > GroupNameRules.length(Self.purposeScheme),
              Self.isToken(draft.purposePrefix, maximumLength: Self.maximumPurposePrefixLength) else {
            throw GroupDefinitionError.invalidPurposePrefix
        }
        try draft.initialRoles.validate()
        if let locale = draft.locale, GroupLabelLocale.isValid(locale) == false {
            throw GroupDefinitionError.invalidLocale
        }
        guard GroupIdentifier.isValid(draft.ownerRoleID) else {
            throw GroupDefinitionError.invalidOwnerRoleID
        }
        guard let agreement = OwnershipAgreement.templates.first(where: { $0.templateID == draft.ownershipTemplateID }) else {
            throw GroupDefinitionError.unknownOwnershipTemplate(draft.ownershipTemplateID)
        }
        guard draft.founders.count <= Self.maximumFounders else {
            throw GroupDefinitionError.tooManyFounders
        }
        for (field, key) in [(FileKey.custodianKey, draft.custodianKey), (FileKey.cellOwnerKey, draft.cellOwnerKey)]
            where Self.isUsable(key) == false {
            throw GroupDefinitionError.invalidKeyDescriptor(field: field.rawValue)
        }
        var uuids = Set<String>()
        var keys = Set<Data>()
        for founder in draft.founders {
            guard Self.isUsable(founder) else {
                throw GroupDefinitionError.invalidKeyDescriptor(field: FileKey.founders.rawValue)
            }
            guard uuids.insert(founder.uuid).inserted else {
                throw GroupDefinitionError.duplicateFounder(founder.uuid)
            }
            guard keys.insert(founder.publicKey).inserted else {
                throw GroupDefinitionError.duplicateFounderKey(founder.uuid)
            }
        }
        guard draft.custodianKey.uuid != draft.cellOwnerKey.uuid,
              draft.custodianKey.publicKey != draft.cellOwnerKey.publicKey else {
            throw GroupDefinitionError.custodianIsCellOwner
        }
        for group in [draft.custodianKey, draft.cellOwnerKey]
            where uuids.contains(group.uuid) || keys.contains(group.publicKey) {
            throw GroupDefinitionError.founderIsGroupIdentity(group.uuid)
        }
        if draft.founders.isEmpty == false {
            // A group whose founders can never meet the template's quorum is
            // a configuration fault now, not a refusal at genesis.
            do {
                _ = try agreement.signingRules(ownerCount: draft.founders.count,
                                               ownerRoleID: OrganizationRole(rawValue: draft.ownerRoleID))
            } catch {
                throw GroupDefinitionError.ownershipTemplateUnmet
            }
        }
        self.anchor = draft.anchor
        self.names = draft.names ?? GroupNames(derivedFrom: draft.anchor)
        self.displayName = draft.displayName
        self.credentialType = draft.credentialType
        self.ownershipTemplateID = draft.ownershipTemplateID
        self.ownerRoleID = draft.ownerRoleID
        self.sealedAt = draft.sealedAt
        self.timeZoneID = draft.timeZoneID
        self.initialRoles = draft.initialRoles
        self.purposePrefix = draft.purposePrefix
        self.founders = draft.founders
        self.custodianKey = draft.custodianKey
        self.cellOwnerKey = draft.cellOwnerKey
        self.keyCustody = draft.keyCustody
        self.messages = draft.messages
        self.locale = draft.locale
        self.trust = draft.trust
    }

    /// The issuer DID of the group: the did:key of `custodianKey`, under
    /// which its role credentials and status lists are signed. What a node
    /// owner lists with `trust.list` and a consumer names in a
    /// `GroupRoleCondition`. Derived from the definition alone; it reads no
    /// key store. Throws only for a key type a did:key cannot name.
    public func issuerDID() throws -> String {
        try IdentityLinkProtocolService.did(for: custodianKey)
    }

    /// The same definition under another trust anchor.
    public func with(trust: GroupTrustAnchor) throws -> GroupDefinition {
        var next = draft
        next.trust = trust
        return try GroupDefinition(validating: next)
    }

    // MARK: File format

    private enum FileKey: String, CodingKey, CaseIterable {
        case anchorID
        case names
        case displayName
        case credentialType
        case founders
        case custodianKey
        case cellOwnerKey
        case ownershipTemplateID
        case ownerRoleID
        case sealedAt
        case timeZoneID
        case initialRoles
        case purposePrefix
        case keyCustody
        case messages
        case locale
        case genesisOpenUntil
    }

    private struct FileNames: Codable {
        var group: String
        var vault: String
    }

    private struct File: Codable {
        var anchorID: String
        var names: FileNames?
        var displayName: String
        var credentialType: String
        var founders: [IdentityPublicKeyDescriptor]
        var custodianKey: IdentityPublicKeyDescriptor
        var cellOwnerKey: IdentityPublicKeyDescriptor
        var ownershipTemplateID: String
        var ownerRoleID: String
        var sealedAt: String
        var timeZoneID: String
        var initialRoles: FileCatalogue
        var purposePrefix: String
        var keyCustody: String
        var messages: [String: String]?
        var locale: String?
        var genesisOpenUntil: String?
    }

    /// The catalogue as the file holds it, before it is checked.
    private struct FileCatalogue: Codable {
        var mode: String
        var roles: [GroupRole]?
    }

    private static let topLevelKeys = Set(FileKey.allCases.map(\.rawValue))
    private static let descriptorKeys: Set<String> = ["uuid", "displayName", "publicKey", "algorithm", "curveType"]
    private static let namesKeys: Set<String> = ["group", "vault"]
    private static let catalogueKeys: Set<String> = ["mode", "roles"]
    private static let roleKeys: Set<String> = ["id", "labels"]

    /// A definition from a start-time file. Reads the JSON object first and
    /// refuses any key the format does not have, then decodes and validates.
    /// The result is pinned.
    public static func decode(_ data: Data) throws -> GroupDefinition {
        try decode(data, recorded: false)
    }

    /// A definition from a node ledger record. As `decode(_:)`, but a genesis
    /// window is refused and the result is anchored in the ledger.
    public static func decodeRecorded(_ data: Data) throws -> GroupDefinition {
        try decode(data, recorded: true)
    }

    private static func decode(_ data: Data, recorded: Bool) throws -> GroupDefinition {
        guard let top = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            throw GroupDefinitionError.notAnObject
        }
        guard Self.holdsNull(top) == false else {
            throw GroupDefinitionError.nullValue
        }
        try refuseUnknownKeys(in: top, allowed: topLevelKeys, path: nil)
        var descriptors: [(String, Any)] = []
        if let founders = top[FileKey.founders.rawValue] as? [Any] {
            descriptors += founders.map { (FileKey.founders.rawValue, $0) }
        }
        for field in [FileKey.custodianKey, FileKey.cellOwnerKey] {
            if let value = top[field.rawValue] {
                descriptors.append((field.rawValue, value))
            }
        }
        for (field, value) in descriptors {
            try refuseUnknownKeys(in: value, allowed: descriptorKeys, path: field)
        }
        try refuseUnknownKeys(in: top[FileKey.names.rawValue], allowed: namesKeys, path: FileKey.names.rawValue)
        if let catalogue = top[FileKey.initialRoles.rawValue] as? [String: Any] {
            try refuseUnknownKeys(in: catalogue, allowed: catalogueKeys, path: FileKey.initialRoles.rawValue)
            for role in catalogue["roles"] as? [Any] ?? [] {
                try refuseUnknownKeys(in: role, allowed: roleKeys, path: FileKey.initialRoles.rawValue + ".roles")
            }
        }
        if recorded, top[FileKey.genesisOpenUntil.rawValue] != nil {
            throw GroupDefinitionError.genesisWindowNotAllowed
        }

        let file: File
        do {
            file = try JSONDecoder().decode(File.self, from: data)
        } catch {
            throw GroupDefinitionError.undecodable
        }
        guard let anchor = try? GroupAnchor(validating: file.anchorID) else {
            throw GroupDefinitionError.invalidAnchor
        }
        var names: GroupNames?
        if let raw = file.names {
            do {
                names = try GroupNames(validatingGroup: raw.group, vault: raw.vault)
            } catch let error as GroupNameError {
                throw GroupDefinitionError.invalidNames(error)
            }
        }
        let catalogue: GroupRoleCatalogue
        switch (file.initialRoles.mode, file.initialRoles.roles) {
        case ("open", nil): catalogue = .open
        case ("closed", let roles?): catalogue = .closed(roles)
        default: throw GroupDefinitionError.invalidRoleCatalogue
        }
        guard let keyCustody = KeyCustodyRequirement(rawValue: file.keyCustody) else {
            throw GroupDefinitionError.undecodable
        }
        let messages: GroupMessageTable
        do {
            messages = try GroupMessageTable(validating: file.messages ?? [:])
        } catch let error as GroupMessageTableError {
            throw GroupDefinitionError.invalidMessages(error)
        }
        return try GroupDefinition(validating: Draft(
            anchor: anchor,
            names: names,
            displayName: file.displayName,
            credentialType: file.credentialType,
            ownershipTemplateID: file.ownershipTemplateID,
            ownerRoleID: file.ownerRoleID,
            sealedAt: file.sealedAt,
            timeZoneID: file.timeZoneID,
            initialRoles: catalogue,
            purposePrefix: file.purposePrefix,
            founders: file.founders,
            custodianKey: file.custodianKey,
            cellOwnerKey: file.cellOwnerKey,
            keyCustody: keyCustody,
            messages: messages,
            locale: file.locale,
            trust: recorded ? .nodeLedger : .pinned(genesisOpenUntil: file.genesisOpenUntil)
        ))
    }

    private static func holdsNull(_ value: Any) -> Bool {
        if value is NSNull { return true }
        if let object = value as? [String: Any] { return object.values.contains(where: holdsNull) }
        if let list = value as? [Any] { return list.contains(where: holdsNull) }
        return false
    }

    private static func refuseUnknownKeys(in value: Any?, allowed: Set<String>, path: String?) throws {
        guard let object = value as? [String: Any] else { return }
        for key in object.keys.sorted() where allowed.contains(key) == false {
            throw GroupDefinitionError.unknownKey(path.map { "\($0).\(key)" } ?? key)
        }
    }

    private var file: File {
        var genesisOpenUntil: String?
        if case .pinned(let until) = trust {
            genesisOpenUntil = until
        }
        let catalogue: FileCatalogue
        switch initialRoles {
        case .open: catalogue = FileCatalogue(mode: "open", roles: nil)
        case .closed(let roles): catalogue = FileCatalogue(mode: "closed", roles: roles)
        }
        return File(
            anchorID: anchor.id,
            names: FileNames(group: names.group, vault: names.vault),
            displayName: displayName,
            credentialType: credentialType,
            founders: founders,
            custodianKey: custodianKey,
            cellOwnerKey: cellOwnerKey,
            ownershipTemplateID: ownershipTemplateID,
            ownerRoleID: ownerRoleID,
            sealedAt: sealedAt,
            timeZoneID: timeZoneID,
            initialRoles: catalogue,
            purposePrefix: purposePrefix,
            keyCustody: keyCustody.rawValue,
            messages: Dictionary(uniqueKeysWithValues: messages.sentences.map { ($0.key.rawValue, $0.value) }),
            locale: locale,
            genesisOpenUntil: genesisOpenUntil
        )
    }

    /// The definition as one fixed sequence of bytes: every field written,
    /// keys sorted. `decode(_:)` of these bytes gives a pinned definition
    /// equal to this one; for a ledger definition use `decodeRecorded(_:)`.
    public func canonicalFileData() throws -> Data {
        try CanonicalPayloadEncoder.data(for: file)
    }

    // MARK: Derivation

    /// Policy version 1: the founders are the owners, under the named template.
    public func initialPolicy() throws -> GovernancePolicy {
        guard founders.isEmpty == false else { throw GroupDefinitionError.noFounders }
        guard let agreement = OwnershipAgreement.templates.first(where: { $0.templateID == ownershipTemplateID }) else {
            throw GroupDefinitionError.unknownOwnershipTemplate(ownershipTemplateID)
        }
        return try GovernancePolicy.ownerGroup(
            policyID: anchor.id,
            version: 1,
            previousPolicyHash: nil,
            owners: founders,
            agreement: agreement,
            ownerRoleID: OrganizationRole(rawValue: ownerRoleID),
            evidence: [],
            validFrom: sealedAt,
            ownerValidFrom: [:]
        )
    }

    /// The seal the founders sign, without signatures.
    public func unsignedSeal() throws -> OrganizationGenesisSeal {
        OrganizationGenesisSeal(
            anchorID: anchor.id,
            displayName: displayName,
            initialPolicyHash: try initialPolicy().policyHash(),
            custodianKey: custodianKey,
            founders: founders,
            sealedAt: sealedAt
        )
    }

    /// From this definition only. The seal hash leaves the signatures out, so
    /// it is known before any founder has signed.
    public func expectedSealHash() throws -> Data {
        try unsignedSeal().sealHash()
    }

    private struct HashedFields: Encodable {
        var anchorID: String
        var names: FileNames
        var displayName: String
        var credentialType: String
        var founders: [IdentityPublicKeyDescriptor]
        var custodianKey: IdentityPublicKeyDescriptor
        var cellOwnerKey: IdentityPublicKeyDescriptor
        var ownershipTemplateID: String
        var ownerRoleID: String
        var sealedAt: String
        var timeZoneID: String
        var purposePrefix: String
        var keyCustody: String
    }

    /// SHA-256 over a tag and the canonical encoding of what makes this the
    /// same group on every start: everything except the initial roles, the
    /// sentences and the trust anchor.
    public func definitionHash() throws -> Data {
        Data(SHA256.hash(data: try definitionHashInput()))
    }

    /// The bytes the definition hash is the SHA-256 of.
    func definitionHashInput() throws -> Data {
        let fields = HashedFields(
            anchorID: anchor.id,
            names: FileNames(group: names.group, vault: names.vault),
            displayName: displayName,
            credentialType: credentialType,
            founders: founders,
            custodianKey: custodianKey,
            cellOwnerKey: cellOwnerKey,
            ownershipTemplateID: ownershipTemplateID,
            ownerRoleID: ownerRoleID,
            sealedAt: sealedAt,
            timeZoneID: timeZoneID,
            purposePrefix: purposePrefix,
            keyCustody: keyCustody.rawValue
        )
        var message = Data(Self.hashDomainSeparator.utf8)
        message.append(try CanonicalPayloadEncoder.data(for: fields))
        return message
    }

    /// True while the definition itself lets the group be founded from empty
    /// storage. A ledger definition never does: its window is a ledger record.
    public func genesisIsOpen(now: Date) -> Bool {
        guard founders.isEmpty == false,
              case .pinned(let genesisOpenUntil?) = trust,
              let until = Self.date(genesisOpenUntil) else {
            return false
        }
        return now < until
    }

    /// The display name in the form it is compared with other groups' names.
    public var foldedDisplayName: String { GroupNameFolding.fold(displayName) }

    // MARK: Many definitions

    /// The identities these groups need in the host's identity vault: for
    /// each definition its cell owner, then its custodian. Pure: an identity
    /// manifest is generated from the same files with no host running.
    public static func identityContexts(of definitions: [GroupDefinition]) -> [GroupIdentityContext] {
        definitions.flatMap { definition in
            [
                GroupIdentityContext(
                    anchor: definition.anchor, context: definition.anchor.ownerContext,
                    role: .cellOwner, key: definition.cellOwnerKey),
                GroupIdentityContext(
                    anchor: definition.anchor, context: definition.anchor.custodianContext,
                    role: .custodian, key: definition.custodianKey),
            ]
        }
    }

    /// What `other` shares with this definition that two groups on one node
    /// may not share, or nil.
    public func conflict(with other: GroupDefinition) -> GroupDefinitionConflict? {
        if anchor == other.anchor {
            return .anchor
        }
        if names.foldedNames.isDisjoint(with: other.names.foldedNames) == false {
            return .cellName
        }
        let mine = [cellOwnerKey, custodianKey]
        let theirs = [other.cellOwnerKey, other.custodianKey]
        if Self.share(mine, theirs) {
            return .groupKey
        }
        if Self.share(mine, other.founders) || Self.share(theirs, founders) {
            return .founderIsGroupIdentity
        }
        if foldedDisplayName == other.foldedDisplayName {
            return .displayName
        }
        return nil
    }

    /// The first pair in `definitions` that may not be on one node together.
    public static func firstConflict(
        in definitions: [GroupDefinition]
    ) -> (first: GroupAnchor, second: GroupAnchor, conflict: GroupDefinitionConflict)? {
        for (index, definition) in definitions.enumerated() {
            for other in definitions[(index + 1)...] {
                if let conflict = definition.conflict(with: other) {
                    return (definition.anchor, other.anchor, conflict)
                }
            }
        }
        return nil
    }

    private static func share(_ a: [IdentityPublicKeyDescriptor], _ b: [IdentityPublicKeyDescriptor]) -> Bool {
        a.contains { x in b.contains { $0.uuid == x.uuid || $0.publicKey == x.publicKey } }
    }

    // MARK: Checks

    static func date(_ raw: String) -> Date? {
        ISO8601DateFormatter().date(from: raw)
    }

    private static func isUsable(_ descriptor: IdentityPublicKeyDescriptor) -> Bool {
        descriptor.uuid.isEmpty == false
            && GroupNameRules.length(descriptor.uuid) <= maximumKeyUUIDLength
            && GroupNameRules.hasUnprintable(descriptor.uuid) == false
            && descriptor.publicKey.isEmpty == false
    }

    /// `UTC`, or an IANA name written as the database writes it: an area, a
    /// `/` and one or two locations, in ASCII letters, digits, `_`, `+` and
    /// `-`. Abbreviations and offsets (`PST`, `GMT+0100`) are refused: which
    /// of them a runtime knows differs. The zone must also be one this
    /// runtime has; a host that cannot show dates in the group's time zone
    /// does not start the group in another.
    static func isTimeZoneID(_ id: String) -> Bool {
        if id == "UTC" { return true }
        let scalars = Array(id.unicodeScalars)
        guard scalars.count <= maximumTimeZoneIDLength else { return false }
        let parts = scalars.split(separator: "/", omittingEmptySubsequences: false)
        guard (2...3).contains(parts.count), let first = parts.first?.first, GroupNameRules.isLetter(first) else {
            return false
        }
        return parts.allSatisfy { part in
            part.isEmpty == false && part.allSatisfy {
                GroupNameRules.isLetter($0) || GroupNameRules.isDigit($0) || $0 == "_" || $0 == "+" || $0 == "-"
            }
        }
    }

    /// Text with no white space and nothing that cannot be shown.
    private static func isToken(_ text: String, maximumLength: Int) -> Bool {
        text.isEmpty == false
            && GroupNameRules.length(text) <= maximumLength
            && GroupNameRules.hasUnprintable(text) == false
            && text.unicodeScalars.contains(where: { $0.properties.isWhitespace }) == false
    }
}
