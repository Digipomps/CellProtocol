// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import HavenCoreSchemas
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif

// Iteration 6, localized-labels.
//
// What a person sees for a role, an action class, an ownership agreement
// template or a signed summary is a label, looked up by an id or a code.
// Role labels are in the group's role catalogue, which the owners govern.
// Action, template and summary labels ship with CellBase, as data
// (`fixtures/interop/v1/group-labels.v1.json`, carried as `GroupLabelsData`).
// None of them is in the policy, and none comes from the group's message
// table, which the node operator writes: what an approver is shown about
// what they sign does not depend on the operator.
//
// A label is looked up as `LocalizationDefaults.resolveText` does it: the
// language asked for, its base language, then the fallback order. A label
// shown from another language than the one asked for is reported as a gap.
// When no language has one, a neutral placeholder with a short fingerprint
// of the id is shown and reported; an id is never shown as a name. A label
// never decides anything: nothing that grants or refuses reads one.

/// A language tag as labels are keyed: `nb-NO`, `en-US`, `nb`. ASCII only,
/// checked as given.
public enum GroupLabelLocale {
    /// The language CellBase's own message table is written in, and what a
    /// group that names no language is shown in.
    public static let neutral = "en-US"
    public static let maximumLength = 35

    /// Two or three ASCII letters, then any number of `-` and one to eight
    /// ASCII letters or digits.
    public static func isValid(_ tag: String) -> Bool {
        let bytes = Array(tag.utf8)
        guard bytes.count <= maximumLength else { return false }
        let parts = bytes.split(separator: UInt8(ascii: "-"), omittingEmptySubsequences: false)
        guard let first = parts.first, (2...3).contains(first.count), first.allSatisfy(isLetter) else {
            return false
        }
        return parts.dropFirst().allSatisfy { part in
            (1...8).contains(part.count) && part.allSatisfy { isLetter($0) || isDigit($0) }
        }
    }

    private static func isLetter(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte) || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
    }

    private static func isDigit(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// A label shown from another language than the one asked for, or not at
/// all. Reported so it can be filled; it never changes a decision.
public struct GroupLabelGap: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case role
        case action
        case template
        case admission
        /// A sentence of the CellBase labels.
        case message
    }

    public var kind: Kind
    /// The id or code that has no label in `locale`.
    public var id: String
    /// The language asked for.
    public var locale: String
    /// The language the label was shown in instead; nil when none had one
    /// and a placeholder was shown.
    public var shownLocale: String?

    public init(kind: Kind, id: String, locale: String, shownLocale: String?) {
        self.kind = kind
        self.id = id
        self.locale = locale
        self.shownLocale = shownLocale
    }
}

/// A label as shown, with the gap it has, if any.
public struct GroupLabel: Equatable, Sendable {
    public var text: String
    public var gap: GroupLabelGap?

    public init(text: String, gap: GroupLabelGap?) {
        self.text = text
        self.gap = gap
    }
}

/// The labels CellBase ships, with the lookups and the summary text built
/// from them.
public struct GroupLabels: Sendable {
    public static let schema = "haven.localization-catalog.v1"
    public static let namespace = "haven.group-labels"

    /// The labels this build ships. Empty when the data cannot be read,
    /// which `GroupLocalizedLabelsTests` rules out: every lookup then shows
    /// a placeholder, and nothing is decided by it.
    public static let shipped: GroupLabels = (try? GroupLabels(json: Data(GroupLabelsData.json.utf8)))
        ?? GroupLabels(messages: [:])

    /// The shipped file, byte for byte.
    public static var shippedJSON: Data { Data(GroupLabelsData.json.utf8) }

    /// Key to language tag to text.
    public let messages: [String: [String: String]]

    init(messages: [String: [String: String]]) {
        self.messages = messages
    }

    /// Reads a label file in the `haven.localization-catalog.v1` envelope.
    public init(json: Data) throws {
        let catalog = try JSONDecoder().decode(LocalizationCatalog.self, from: json)
        guard catalog.schema == Self.schema, catalog.namespace == Self.namespace else {
            throw Swift.DecodingError.dataCorrupted(.init(codingPath: [], debugDescription: "not the group labels"))
        }
        var messages: [String: [String: String]] = [:]
        for (key, message) in catalog.messages {
            var values: [String: String] = [:]
            for (locale, translation) in message.translations where GroupLabelLocale.isValid(locale) {
                values[locale] = translation.value
            }
            messages[key] = values
        }
        self.messages = messages
    }

    // MARK: Lookup

    /// The text for `key` in `locale`, by the fallback order, and the gap
    /// when it is not in `locale` itself. Nil when no language has it.
    public func message(_ key: String, locale: String) -> (text: String, shownLocale: String, isGap: Bool)? {
        Self.resolve(messages[key] ?? [:], locale: locale)
    }

    static func resolve(_ values: [String: String], locale: String) -> (text: String, shownLocale: String, isGap: Bool)? {
        guard let resolved = LocalizationDefaults.resolveText(values: values, requestedLocale: locale),
              let shown = resolved.resolvedLocale else {
            return nil
        }
        return (resolved.value, shown, shown != LocalizationDefaults.normalizedLocale(locale))
    }

    /// The sentence for `key` with each `{name}` replaced by its value, once:
    /// a value is never read as a pattern. A key no language has gives the
    /// key itself, which a test rules out for every key CellBase uses.
    public func sentence(_ key: String, _ values: [String: String] = [:], locale: String, gaps: inout [GroupLabelGap]) -> String {
        guard let found = message(key, locale: locale) else {
            gaps.append(GroupLabelGap(kind: .message, id: key, locale: locale, shownLocale: nil))
            return key
        }
        if found.isGap {
            gaps.append(GroupLabelGap(kind: .message, id: key, locale: locale, shownLocale: found.shownLocale))
        }
        return Self.fill(found.text, values)
    }

    static func fill(_ pattern: String, _ values: [String: String]) -> String {
        var out = ""
        var rest = Substring(pattern)
        while let open = rest.firstIndex(of: "{") {
            out += rest[..<open]
            let after = rest.index(after: open)
            guard let close = rest[after...].firstIndex(of: "}") else {
                out += rest[open...]
                return out
            }
            let name = String(rest[after..<close])
            if let value = values[name] {
                out += value
            } else {
                out += rest[open...close]
            }
            rest = rest[rest.index(after: close)...]
        }
        out += rest
        return out
    }

    /// A short fingerprint of `text`: the first three bytes of its SHA-256,
    /// in hex, as `7f3a·c2`.
    public static func fingerprint(_ text: String) -> String {
        let hex = SHA256.hash(data: Data(text.utf8)).prefix(3).map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(4)) + "\u{00B7}" + String(hex.dropFirst(4))
    }

    /// What is shown when nothing names `id`: the neutral name for its kind
    /// and a fingerprint of the id.
    func placeholder(_ unknownKey: String, id: String, locale: String, gaps: inout [GroupLabelGap]) -> String {
        sentence("label.placeholder", [
            "name": sentence(unknownKey, locale: locale, gaps: &gaps),
            "fingerprint": Self.fingerprint(id),
        ], locale: locale, gaps: &gaps)
    }

    private func label(_ key: String, kind: GroupLabelGap.Kind, id: String, unknownKey: String, locale: String) -> GroupLabel {
        var gaps: [GroupLabelGap] = []
        if let found = message(key, locale: locale) {
            return GroupLabel(text: found.text, gap: found.isGap
                ? GroupLabelGap(kind: kind, id: id, locale: locale, shownLocale: found.shownLocale) : nil)
        }
        let text = placeholder(unknownKey, id: id, locale: locale, gaps: &gaps)
        return GroupLabel(text: text, gap: GroupLabelGap(kind: kind, id: id, locale: locale, shownLocale: nil))
    }

    /// The name of an action class. Classes that share a name (`role.issue`
    /// and `role.revoke`) have the same text.
    public func actionName(_ actionClass: String, locale: String) -> GroupLabel {
        label("action." + actionClass, kind: .action, id: actionClass, unknownKey: "action.unknown", locale: locale)
    }

    /// The name of an ownership agreement template, by its id.
    public func templateName(_ templateID: String, locale: String) -> GroupLabel {
        label("template." + templateID, kind: .template, id: templateID, unknownKey: "template.unknown", locale: locale)
    }

    /// How a member was admitted, by the credential's `admittedVia`.
    public func admissionName(_ admittedVia: String, locale: String) -> GroupLabel {
        let found = label("admitted-via." + admittedVia, kind: .admission, id: admittedVia,
                          unknownKey: "admitted-via.unknown", locale: locale)
        if found.gap?.shownLocale == nil, found.gap != nil {
            // An unknown route is named as one, not with a fingerprint.
            var gaps: [GroupLabelGap] = []
            return GroupLabel(text: sentence("admitted-via.unknown", locale: locale, gaps: &gaps), gap: found.gap)
        }
        return found
    }

    /// The name of a role: its label in the catalogue; when the catalogue
    /// has none, the name of its place in `policy` (owner role, a moderator
    /// role, member role); otherwise a placeholder with a fingerprint of the
    /// id. The place is read from the policy's fields, never from the id.
    public func roleName(
        _ roleID: String,
        catalogue: GroupRoleCatalogue,
        policy: GovernancePolicy? = nil,
        locale: String
    ) -> GroupLabel {
        if let role = catalogue.role(roleID), let found = Self.resolve(role.labels, locale: locale) {
            return GroupLabel(text: found.text, gap: found.isGap
                ? GroupLabelGap(kind: .role, id: roleID, locale: locale, shownLocale: found.shownLocale) : nil)
        }
        if let policy {
            let place: String?
            if roleID == policy.ownerRoleID.rawValue {
                place = "role.owner"
            } else if policy.moderatorRoleIDs.contains(OrganizationRole(rawValue: roleID)) {
                place = "role.moderator"
            } else if roleID == policy.memberRoleID?.rawValue {
                place = "role.member"
            } else {
                place = nil
            }
            if let place, let found = message(place, locale: locale) {
                return GroupLabel(text: found.text, gap: found.isGap
                    ? GroupLabelGap(kind: .role, id: roleID, locale: locale, shownLocale: found.shownLocale) : nil)
            }
        }
        var gaps: [GroupLabelGap] = []
        let text = placeholder("role.unknown", id: roleID, locale: locale, gaps: &gaps)
        return GroupLabel(text: text, gap: GroupLabelGap(kind: .role, id: roleID, locale: locale, shownLocale: nil))
    }

    /// An identity as named in `names`, or by its suffix. With `withSuffix`,
    /// a named identity is said with its suffix too, so an approver knows
    /// which identity it is.
    ///
    /// The suffix is always the last four characters of the identity's
    /// did:key, whichever id a summary keys it by: `keys` maps a uuid to the
    /// DID of the key the group has for it. One identity has one suffix on
    /// the form, in the summary the approver signs, in role rows and in the
    /// journal, and it is taken from the key, not from a field anybody types.
    func identityName(
        _ id: String, names: [String: String], keys: [String: String] = [:], locale: String,
        withSuffix: Bool = false, gaps: inout [GroupLabelGap]
    ) -> String {
        let key = keys[id] ?? id
        let suffix = Self.identitySuffix(key)
        if let name = names[id] ?? names[key], name.isEmpty == false {
            return withSuffix ? sentence("identity.named", ["name": name, "suffix": suffix], locale: locale, gaps: &gaps) : name
        }
        return sentence("identity.short", ["suffix": suffix], locale: locale, gaps: &gaps)
    }

    /// The suffix an identity is shown by: the last four characters of
    /// `id`, which is its did:key wherever the group has its key.
    public static func identitySuffix(_ id: String) -> String {
        String(id.suffix(4))
    }

    /// The did:key of a descriptor's key, or nil for a key that has none.
    public static func did(of descriptor: IdentityPublicKeyDescriptor) -> String? {
        try? IdentityLinkProtocolService.identity(from: descriptor).did()
    }

    /// The suffix a descriptor's identity is shown by: from its did:key,
    /// and from its uuid only for a key that has no DID.
    public static func identitySuffix(of descriptor: IdentityPublicKeyDescriptor) -> String {
        identitySuffix(did(of: descriptor) ?? descriptor.uuid)
    }

    /// uuid to did:key for every member of `policies`: what a summary that
    /// names people by uuid is shown with, so they get the suffix of their
    /// key, as in a role summary that names them by DID.
    public static func identityKeys(_ policies: [GovernancePolicy?]) -> [String: String] {
        var keys: [String: String] = [:]
        for policy in policies.compactMap({ $0 }) {
            for member in policy.members where keys[member.identity.uuid] == nil {
                if let did = did(of: member.identity) {
                    keys[member.identity.uuid] = did
                }
            }
        }
        return keys
    }

    /// An ISO 8601 time as a date in the label pattern of `locale`, in
    /// `timeZoneID`. A time that does not parse is shown as given.
    func date(_ iso: String, timeZoneID: String, locale: String, gaps: inout [GroupLabelGap]) -> String {
        guard let date = GroupDefinition.date(iso) else { return iso }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: timeZoneID) ?? TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = sentence("format.date", locale: locale, gaps: &gaps)
        return formatter.string(from: date)
    }
}

// MARK: - Summary text

/// What one revoked credential was, for a revocation summary.
public struct GroupSummaryCredential: Equatable, Sendable {
    public var roleID: String
    public var holder: String

    public init(roleID: String, holder: String) {
        self.roleID = roleID
        self.holder = holder
    }
}

/// What a summary is shown with. Everything here only names; none of it is
/// signed or decides anything.
public struct GroupSummaryContext: Sendable {
    /// The approver's language.
    public var locale: String
    /// The role catalogue the role labels come from. For a catalogue
    /// proposal, the proposed catalogue.
    public var catalogue: GroupRoleCatalogue
    /// For a catalogue proposal: the catalogue in force, so that a role
    /// that keeps its id and changes its label is said to change.
    public var previousCatalogue: GroupRoleCatalogue?
    /// The policy in force, for the names of roles by their place in it.
    public var policy: GovernancePolicy?
    /// For an amendment: the proposed policy.
    public var nextPolicy: GovernancePolicy?
    /// Identity (uuid or DID) to display name.
    public var names: [String: String]
    /// Credential id to what it is, for a revocation.
    public var credentials: [String: GroupSummaryCredential]
    /// Dates are shown in this time zone.
    public var timeZoneID: String
    /// When it is shown (ISO 8601), so that a date that is today is said
    /// as today. Nil: every date is said as a date.
    public var now: String?
    /// For a line in the group's journal rather than for an approver: names
    /// without their identity suffix, no dates on what an amendment grants,
    /// and no line saying which version becomes which.
    public var journal: Bool

    public init(
        locale: String,
        catalogue: GroupRoleCatalogue,
        policy: GovernancePolicy? = nil,
        nextPolicy: GovernancePolicy? = nil,
        names: [String: String] = [:],
        credentials: [String: GroupSummaryCredential] = [:],
        timeZoneID: String = "UTC",
        previousCatalogue: GroupRoleCatalogue? = nil,
        now: String? = nil,
        journal: Bool = false
    ) {
        self.locale = locale
        self.catalogue = catalogue
        self.previousCatalogue = previousCatalogue
        self.policy = policy
        self.nextPolicy = nextPolicy
        self.names = names
        self.credentials = credentials
        self.timeZoneID = timeZoneID
        self.now = now
        self.journal = journal
    }
}

/// A signed summary as an approver reads it.
public struct GroupSummaryText: Equatable, Sendable {
    /// The summary's code, or nil for a summary this build cannot read.
    public var code: String?
    /// The sentences, without the reference.
    public var text: String
    /// The fingerprint of the signed summary (`GroupLabels.fingerprint`).
    public var fingerprint: String
    /// The text and its reference, as shown.
    public var display: String
    /// Every label shown from another language or as a placeholder.
    public var gaps: [GroupLabelGap]
}

extension GroupLabels {
    /// The summary an approver signs over, as text in `context.locale`,
    /// with the fingerprint of the signed summary. Only the CellBase labels
    /// and the catalogue name things here.
    public func render(_ payloadSummary: String, context: GroupSummaryContext) -> GroupSummaryText {
        let locale = context.locale
        var gaps: [GroupLabelGap] = []
        let fingerprint = Self.fingerprint(payloadSummary)
        var parts: [String] = []
        let summary = OrganizationSummary.decode(payloadSummary)
        let separator = sentence("separator.list", locale: locale, gaps: &gaps)

        func role(_ id: String, _ policy: GovernancePolicy?) -> String {
            let found = roleName(id, catalogue: context.catalogue, policy: policy, locale: locale)
            if let gap = found.gap { gaps.append(gap) }
            return found.text
        }
        let keys = Self.identityKeys([context.policy, context.nextPolicy])
        func name(_ id: String) -> String {
            identityName(id, names: context.names, keys: keys, locale: locale, withSuffix: context.journal == false,
                         gaps: &gaps)
        }
        func say(_ key: String, _ values: [String: String]) {
            parts.append(sentence(key, values, locale: locale, gaps: &gaps))
        }

        switch summary.flatMap({ OrganizationSummary.Code(rawValue: $0.code) }) {
        case .roleIssue?:
            let summary = summary!
            var values = [
                "group": summary.text("group") ?? "?",
                "holder": name(summary.text("holder") ?? "?"),
                "role": role(summary.text("role") ?? "?", context.policy),
                "validUntil": date(summary.text("validUntil") ?? "?", timeZoneID: context.timeZoneID,
                                   locale: locale, gaps: &gaps),
            ]
            var key = "summary.role-issue"
            if let via = summary.text("admittedVia") {
                let found = admissionName(via, locale: locale)
                if let gap = found.gap { gaps.append(gap) }
                values["admittedVia"] = found.text
                key = "summary.member-admit"
            }
            if let cohort = summary.text("cohort") {
                values["cohort"] = cohort
                key += "-cohort"
            }
            say(key, values)
        case .roleRevoke?:
            let summary = summary!
            let credentials = summary.list("credentials").map { id -> String in
                if let known = context.credentials[id] {
                    return sentence("summary.credential", [
                        "role": role(known.roleID, context.policy),
                        "holder": name(known.holder),
                    ], locale: locale, gaps: &gaps)
                }
                return sentence("credential.short", ["suffix": String(id.suffix(4))], locale: locale, gaps: &gaps)
            }
            // One credential is said as the role it was; more as a count.
            say(summary.text("count") == "1" ? "summary.role-revoke-one" : "summary.role-revoke", [
                "group": summary.text("group") ?? "?",
                "count": summary.text("count") ?? "?",
                "credentials": credentials.joined(separator: separator),
                "sequence": summary.text("sequence") ?? "?",
            ])
        case .statusListGenesis?:
            say("summary.status-list-genesis", [:])
        case .policyAmend?:
            let date = { (iso: String) -> String in
                self.date(iso, timeZoneID: context.timeZoneID, locale: locale, gaps: &gaps)
            }
            renderAmendment(summary!, context: context, separator: separator, role: role, name: name, date: date,
                            say: say, note: { gaps.append($0) })
        case .catalogue?:
            let summary = summary!
            say("summary.catalogue", [
                "version": summary.text("version") ?? "?",
                "roles": summary.list("roles").map { role($0, context.policy) }.joined(separator: separator),
            ])
            // A role that keeps its id and changes its label in this
            // language is said, old and new, so a relabelling never reads
            // as no change.
            if case .closed(let before)? = context.previousCatalogue {
                for id in summary.list("roles") {
                    guard let old = before.first(where: { $0.id == id }), context.catalogue.role(id) != nil else {
                        continue
                    }
                    let from = roleName(id, catalogue: .closed([old]), locale: locale)
                    let to = roleName(id, catalogue: context.catalogue, locale: locale)
                    guard from.text != to.text else { continue }
                    if let gap = from.gap { gaps.append(gap) }
                    if let gap = to.gap { gaps.append(gap) }
                    say("summary.catalogue-relabel", [
                        "from": from.text, "to": to.text, "fingerprint": Self.fingerprint(id),
                    ])
                }
            }
        case .catalogueOpen?:
            say("summary.catalogue-open", ["version": summary!.text("version") ?? "?"])
        case nil:
            gaps.append(GroupLabelGap(kind: .message, id: "summary", locale: locale, shownLocale: nil))
            say("summary.unknown", [:])
        }
        let text = parts.joined(separator: " ")
        let reference = sentence("summary.reference", ["fingerprint": fingerprint], locale: locale, gaps: &gaps)
        var unique: [GroupLabelGap] = []
        for gap in gaps where unique.contains(gap) == false {
            unique.append(gap)
        }
        return GroupSummaryText(
            code: summary?.code, text: text, fingerprint: fingerprint,
            display: text + " " + reference, gaps: unique)
    }

    private func renderAmendment(
        _ summary: OrganizationSummary,
        context: GroupSummaryContext,
        separator: String,
        role: (String, GovernancePolicy?) -> String,
        name: (String) -> String,
        date: (String) -> String,
        say: (String, [String: String]) -> Void,
        note: (GroupLabelGap) -> Void
    ) {
        let locale = context.locale
        let after = context.nextPolicy ?? context.policy
        // "<roleID> <uuid>" pairs, said once per role, in role id order.
        func byRole(_ pairs: [String]) -> [(role: String, ids: [String])] {
            var out: [(role: String, ids: [String])] = []
            for pair in pairs {
                let pieces = pair.split(separator: " ", maxSplits: 1).map(String.init)
                guard pieces.count == 2 else { continue }
                if let index = out.firstIndex(where: { $0.role == pieces[0] }) {
                    out[index].ids.append(pieces[1])
                } else {
                    out.append((pieces[0], [pieces[1]]))
                }
            }
            return out
        }
        // Who gets a role is said first, with the day they get it from when
        // all of them get it from the same day, and that day as today when
        // it is the day the summary is shown. A member's `validFrom` is when
        // the change was proposed; nobody gets a role before the vault signs
        // it, so a day already past is said as the day the summary is shown
        // (the later of `validFrom` and `now`).
        let today = context.now.map(date)
        let shownAt = context.now.flatMap(GroupDefinition.date)
        func from(_ validFrom: String) -> String {
            if let shownAt, let at = GroupDefinition.date(validFrom), at < shownAt, let now = context.now {
                return date(now)
            }
            return date(validFrom)
        }
        for (roleID, ids) in byRole(summary.list("granted")) {
            var values = ["names": ids.map(name).joined(separator: separator), "role": role(roleID, after)]
            var key = "summary.policy.role-granted"
            let days = Set(ids.map { id in
                context.nextPolicy?.members.first { $0.identity.uuid == id }.map { from($0.validFrom) }
            })
            if context.journal == false, days.count == 1, let day = days.first ?? nil {
                if day == today {
                    key = "summary.policy.role-granted-today"
                } else {
                    key = "summary.policy.role-granted-from"
                    values["date"] = day
                }
            }
            say(key, values)
        }
        for (roleID, ids) in byRole(summary.list("withdrawn")) {
            say("summary.policy.role-withdrawn", [
                "names": ids.map(name).joined(separator: separator), "role": role(roleID, context.policy),
            ])
        }
        if context.journal == false {
            say("summary.policy-amend", ["from": summary.text("from") ?? "?", "to": summary.text("to") ?? "?"])
        }
        let changed = summary.list("membersChanged")
        if changed.isEmpty == false {
            say("summary.policy.members-changed", ["names": changed.map(name).joined(separator: separator)])
        }
        switch summary.text("membershipRule") {
        case "added"?: say("summary.policy.membership-rule-added", [:])
        case "removed"?: say("summary.policy.membership-rule-removed", [:])
        case "changed"?: say("summary.policy.membership-rule-changed", [:])
        default: break
        }
        let actions = summary.list("actions")
        if actions.isEmpty == false {
            var names: [String] = []
            for action in actions {
                let found = actionName(action, locale: locale)
                if let gap = found.gap { note(gap) }
                if names.contains(found.text) == false { names.append(found.text) }
            }
            say("summary.policy.rules-changed", ["actions": names.joined(separator: separator)])
        }
        if let rule = summary.text("amendmentRuleID") {
            say("summary.policy.amendment-rule", ["fingerprint": Self.fingerprint(rule)])
        }
        if let owner = summary.text("ownerRoleID") {
            say("summary.policy.owner-role", ["role": role(owner, after)])
        }
        if let member = summary.text("memberRoleID") {
            if member.isEmpty {
                say("summary.policy.member-role-removed", [:])
            } else {
                say("summary.policy.member-role", ["role": role(member, after)])
            }
        }
        if let template = summary.text("template") {
            let found = templateName(template, locale: locale)
            if let gap = found.gap { note(gap) }
            say("summary.policy.template", ["template": found.text])
        }
        let added = summary.list("rolesAdded")
        if added.isEmpty == false {
            say("summary.policy.roles-added", ["roles": added.map { role($0, after) }.joined(separator: separator)])
        }
        let removed = summary.list("rolesRemoved")
        if removed.isEmpty == false {
            say("summary.policy.roles-removed", [
                "roles": removed.map { role($0, context.policy) }.joined(separator: separator),
            ])
        }
    }
}
