// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// A group cell answers with sentences a surface binds to as they are, and the
// group's owner surface shows words of its own. Both are data: each has a
// code, and a group's definition may carry its own wording for any of them.
// One table per group holds both, so the words on a group's surface are the
// words its definition declares. CellBase ships one neutral English table and
// no other sentence.

/// The sentences a group cell can say. The raw value is the code a state
/// carries next to the rendered sentence, and the key a definition file uses.
public enum GroupMessageCode: String, CaseIterable, Sendable, Codable {
    /// Said whenever the group key is held in software. Never empty, and
    /// never shorter than `GroupMessageTable.minimumKeyNoteLetters` letters.
    case keyNoteSoftware = "key.note.software"

    case templateRolesOneGovernanceAll = "agreement.template.roles-one-governance-all"
    case templateAllTwo = "agreement.template.all-two"
    case templateOneAlone = "agreement.template.one-alone"
    case templateTwoOfThree = "agreement.template.two-of-three"

    case requiresOne = "requires.one"
    case requiresTwo = "requires.two"
    case requiresThree = "requires.three"
    case requiresCount = "requires.count"
    case requiresAll = "requires.all"
    case requiresUnknown = "requires.unknown"
    /// Moderators a clause needs: one, and any other number.
    case requiresModeratorOne = "requires.moderator-one"
    case requiresModeratorCount = "requires.moderator-count"
    /// Two requirements of one clause, both needed.
    case requiresBoth = "requires.both"
    /// Two clauses (of one rule or of two rules covering the action), either
    /// enough.
    case requiresEither = "requires.either"

    case policyLabel = "policy.label"
    case ownerSince = "owner.since"
    case actionRole = "action.role"
    case actionOwner = "action.owner"
    case actionAgreement = "action.agreement"
    /// Shown only for a policy with a rule for `membership.*`.
    case actionMembership = "action.membership"

    case roleValidUntil = "role.valid-until"
    case roleGivenBy = "role.given-by"
    case identityShort = "identity.short"
    case holderUnknown = "holder.unknown"
    case roleStatusActive = "role.status.active"
    case roleStatusRevoked = "role.status.revoked"
    /// How many roles are in force: exactly one, and any other number.
    case rolesCountOne = "roles.count.one"
    case rolesCountMany = "roles.count.many"
    /// The count when some are revoked: `{active}` is one of the two above.
    case rolesCountWithRevoked = "roles.count.with-revoked"

    case proposalTitleRoleIssue = "proposal.title.role-issue"
    case proposalTitleRoleRevoke = "proposal.title.role-revoke"
    case proposalTitlePolicyAmend = "proposal.title.policy-amend"
    case proposalTitlePolicyAmendVersion = "proposal.title.policy-amend-version"
    case proposalTitleCatalogue = "proposal.title.role-catalogue"
    case proposalExpires = "proposal.expires"
    case proposalRule = "proposal.rule"
    /// Not a sentence: the name a surface gives what decides `role.*`, said
    /// as `{rule}`. Chosen by the action class; a rule id is never shown.
    case ruleRoles = "rule.roles"
    /// Not a sentence: the name a surface gives what decides `policy.amend`.
    case ruleGovernance = "rule.governance"
    /// Not a sentence: the name a surface gives what decides `membership.*`.
    case ruleMembership = "rule.membership"

    /// What a closed catalogue proposal says it applies: the role ids.
    case catalogueSummary = "catalogue.summary"
    /// What an open catalogue proposal says it applies.
    case catalogueSummaryOpen = "catalogue.summary-open"

    case journalCreated = "journal.created"
    case journalApproved = "journal.approved"
    case journalRejected = "journal.rejected"
    case journalExpired = "journal.expired"
    case journalFailed = "journal.failed"

    case recipientNotFound = "recipient.not-found"
    case recipientResolved = "recipient.resolved"
    case newRolePreview = "new-role.preview"
    case newRolePreviewCohort = "new-role.preview-cohort"
    case newRoleRule = "new-role.rule"

    /// A date pattern, not a sentence: day, month and year.
    case dateFormat = "format.date"
    /// A date pattern, not a sentence: day and month.
    case dayMonthFormat = "format.day-month"
    /// A date pattern, not a sentence: day, month, hour and minute.
    case dayMonthTimeFormat = "format.day-month-time"

    /// Not a sentence: what stands between the details of one role.
    case detailSeparator = "separator.details"
    /// Not a sentence: what stands between the names in a list of people.
    case nameSeparator = "separator.names"

    // The words of the owner surface (`GroupSurfaceConfiguration`): each is
    // shown once, on the surface `surface` names.
    case ownerTitle = "owner.title"
    case ownerAbout = "owner.about"
    case ownerPendingHeading = "owner.pending.heading"
    case ownerPendingApprove = "owner.pending.approve"
    case ownerPendingReject = "owner.pending.reject"
    case ownerOwnersHeading = "owner.owners.heading"
    case ownerOwnersPropose = "owner.owners.propose"
    case ownerAgreementHeading = "owner.agreement.heading"
    case ownerAgreementSwitch = "owner.agreement.switch"
    case ownerAgreementChoose = "owner.agreement.choose"
    case ownerAgreementPropose = "owner.agreement.propose"
    case ownerAgreementNote = "owner.agreement.note"
    case ownerRolesHeading = "owner.roles.heading"
    case ownerRolesRevoke = "owner.roles.revoke"
    case ownerRolesNew = "owner.roles.new"
    case ownerJournalHeading = "owner.journal.heading"

    case newRoleTitle = "new-role.title"
    case newRoleRecipient = "new-role.recipient"
    case newRoleRecipientPlaceholder = "new-role.recipient.placeholder"
    case newRoleRole = "new-role.role"
    case newRoleRolePlaceholder = "new-role.role.placeholder"
    case newRoleCohort = "new-role.cohort"
    case newRoleCohortPlaceholder = "new-role.cohort.placeholder"
    case newRoleValidUntil = "new-role.valid-until"
    /// The hint in the date field. When a group does not word it, it is the
    /// group's own `format.date` in lower case, so a date typed as the hint
    /// shows is a date the cell takes.
    case newRoleValidUntilPlaceholder = "new-role.valid-until.placeholder"
    case newRolePreviewHeading = "new-role.preview.heading"
    case newRoleSubmit = "new-role.submit"
    case newRoleCancel = "new-role.cancel"

    /// The owner surface this code is shown on, or nil for a sentence the
    /// cell says.
    public var surface: GroupSurface? {
        switch self {
        case .ownerTitle, .ownerAbout, .ownerPendingHeading, .ownerPendingApprove, .ownerPendingReject,
             .ownerOwnersHeading, .ownerOwnersPropose, .ownerAgreementHeading, .ownerAgreementSwitch,
             .ownerAgreementChoose, .ownerAgreementPropose, .ownerAgreementNote, .ownerRolesHeading,
             .ownerRolesRevoke, .ownerRolesNew, .ownerJournalHeading:
            return .owner
        case .newRoleTitle, .newRoleRecipient, .newRoleRecipientPlaceholder, .newRoleRole,
             .newRoleRolePlaceholder, .newRoleCohort, .newRoleCohortPlaceholder, .newRoleValidUntil,
             .newRoleValidUntilPlaceholder, .newRolePreviewHeading, .newRoleSubmit, .newRoleCancel:
            return .newRole
        default:
            return nil
        }
    }

    /// The names a sentence for this code may use as `{name}`.
    public var placeholders: Set<String> {
        switch self {
        case .requiresCount, .requiresModeratorCount: return ["count"]
        case .requiresBoth, .requiresEither: return ["first", "second"]
        case .policyLabel: return ["version", "date"]
        case .ownerSince, .roleValidUntil, .proposalExpires: return ["date"]
        case .roleGivenBy: return ["names"]
        case .identityShort: return ["suffix"]
        case .proposalTitlePolicyAmendVersion: return ["version"]
        case .proposalRule: return ["rule", "requires", "approved"]
        case .journalCreated, .journalExpired, .journalFailed: return ["summary"]
        case .journalApproved, .journalRejected: return ["actor", "summary"]
        case .recipientResolved: return ["label", "suffix"]
        case .newRolePreview: return ["group", "who", "role", "date"]
        case .newRolePreviewCohort: return ["group", "who", "role", "cohort", "date"]
        case .ownerTitle, .newRoleTitle: return ["group"]
        case .newRoleRule: return ["rule", "requires"]
        case .catalogueSummary: return ["roles"]
        case .rolesCountMany: return ["count"]
        case .rolesCountWithRevoked: return ["active", "count"]
        default: return []
        }
    }

    /// The names a sentence for this code must use. A group words a sentence
    /// as it likes, but it does not leave out what the sentence is there to
    /// say: who gets which role, which rule decides, how many. Everything
    /// the code has, except the group's own name in the two previews and the
    /// two surface titles.
    public var requiredPlaceholders: Set<String> {
        switch self {
        case .newRolePreview, .newRolePreviewCohort, .ownerTitle, .newRoleTitle:
            return placeholders.subtracting(["group"])
        default: return placeholders
        }
    }

    /// True for the codes whose text is a date pattern.
    public var isDatePattern: Bool {
        self == .dateFormat || self == .dayMonthFormat || self == .dayMonthTimeFormat
    }

    /// True for the codes whose text stands between two others.
    public var isSeparator: Bool { self == .detailSeparator || self == .nameSeparator }

    /// The code that names what decides an action class. Read from the
    /// action class, never from a rule id, so any rule covering the class
    /// is named the same.
    public static func rule(forActionClass actionClass: String) -> GroupMessageCode? {
        if actionClass == OrganizationActionClass.policyAmend { return .ruleGovernance }
        if OrganizationActionClass.roleActions.contains(actionClass) { return .ruleRoles }
        if OrganizationActionClass.membershipActions.contains(actionClass) { return .ruleMembership }
        return nil
    }

    /// The label code of an ownership agreement template, when it is one of
    /// the templates CellBase ships. The template id means nothing; the
    /// code is the protocol's readable key for its label.
    public static func template(_ templateID: String) -> GroupMessageCode? {
        switch templateID {
        case OwnershipAgreement.rolesOneGovernanceAll.templateID: return .templateRolesOneGovernanceAll
        case OwnershipAgreement.allTwo.templateID: return .templateAllTwo
        case OwnershipAgreement.oneAlone.templateID: return .templateOneAlone
        case OwnershipAgreement.twoOfThree.templateID: return .templateTwoOfThree
        default: return nil
        }
    }

    /// The sentence CellBase ships.
    public var neutralEnglish: String {
        switch self {
        case .keyNoteSoftware: return "Test key: the group key is held in software on this node."
        case .templateRolesOneGovernanceAll: return "Roles: one owner · Governance: all owners"
        case .templateAllTwo: return "Everything needs two owners"
        case .templateOneAlone: return "One owner alone for everything"
        case .templateTwoOfThree: return "Two of three owners for everything"
        case .requiresOne: return "one owner"
        case .requiresTwo: return "two owners"
        case .requiresThree: return "three owners"
        case .requiresCount: return "{count} owners"
        case .requiresAll: return "all owners"
        case .requiresUnknown: return "unknown"
        case .requiresModeratorOne: return "one moderator"
        case .requiresModeratorCount: return "{count} moderators"
        case .requiresBoth: return "{first} and {second}"
        case .requiresEither: return "{first}, or {second}"
        case .policyLabel: return "Policy v{version} · since {date}"
        case .ownerSince: return "owner since {date}"
        case .actionRole: return "Give or revoke a role"
        case .actionOwner: return "Add or remove an owner"
        case .actionAgreement: return "Change the ownership agreement"
        case .actionMembership: return "Admit or remove members"
        case .roleValidUntil: return "valid until {date}"
        case .roleGivenBy: return "given by {names}"
        case .identityShort: return "identity …{suffix}"
        case .holderUnknown: return "unknown"
        case .roleStatusActive: return "active"
        case .roleStatusRevoked: return "revoked"
        case .rolesCountOne: return "1 active"
        case .rolesCountMany: return "{count} active"
        case .rolesCountWithRevoked: return "{active}, {count} revoked"
        case .proposalTitleRoleIssue: return "Give role"
        case .proposalTitleRoleRevoke: return "Revoke role"
        case .proposalTitlePolicyAmend: return "Change policy"
        case .proposalTitlePolicyAmendVersion: return "Change policy (v{version})"
        case .proposalTitleCatalogue: return "Change role catalogue"
        case .catalogueSummary: return "Role catalogue: {roles}"
        case .catalogueSummaryOpen: return "Role catalogue: any role"
        case .proposalExpires: return "Expires {date}."
        case .proposalRule: return "Rule \"{rule}\" needs {requires}. {approved} approved."
        case .ruleRoles: return "roles"
        case .ruleGovernance: return "governance"
        case .ruleMembership: return "membership"
        case .journalCreated: return "Proposal: {summary}"
        case .journalApproved: return "Approved by {actor}: {summary}"
        case .journalRejected: return "Rejected by {actor}: {summary}"
        case .journalExpired: return "Expired: {summary}"
        case .journalFailed: return "Not signed: {summary}"
        case .recipientNotFound: return "No recipient found for this reference."
        case .recipientResolved: return "{label} (identity …{suffix})"
        case .newRolePreview:
            return "{group} confirms that {who} is {role}, valid until {date}. The credential can be revoked."
        case .newRolePreviewCohort:
            return "{group} confirms that {who} is {role} in the cohort {cohort}, valid until {date}. The credential can be revoked."
        case .newRoleRule:
            return "Rule \"{rule}\" needs {requires}. You approve with a passkey, and the vault signs."
        case .dateFormat: return "yyyy-MM-dd"
        case .dayMonthFormat: return "MM-dd"
        case .dayMonthTimeFormat: return "MM-dd HH:mm"
        case .detailSeparator: return " · "
        case .nameSeparator: return ", "
        case .ownerTitle: return "{group}"
        case .ownerAbout: return "The owners of this group decide together what the group signs."
        case .ownerPendingHeading: return "Awaiting approval"
        case .ownerPendingApprove: return "Approve with passkey"
        case .ownerPendingReject: return "Reject"
        case .ownerOwnersHeading: return "Owners"
        case .ownerOwnersPropose: return "Propose a new owner"
        case .ownerAgreementHeading: return "Ownership agreement"
        case .ownerAgreementSwitch: return "Switch to another agreement"
        case .ownerAgreementChoose: return "Choose a template"
        case .ownerAgreementPropose: return "Propose change"
        case .ownerAgreementNote:
            return "A change becomes a new policy version and must be approved under the governance rule."
        case .ownerRolesHeading: return "Issued roles"
        case .ownerRolesRevoke: return "Revoke"
        case .ownerRolesNew: return "Give role"
        case .ownerJournalHeading: return "Journal"
        case .newRoleTitle: return "Give a role in {group}"
        case .newRoleRecipient: return "Recipient (invitation code or identity)"
        case .newRoleRecipientPlaceholder: return "e.g. K7QX-2M"
        case .newRoleRole: return "Role"
        case .newRoleRolePlaceholder: return "Choose a role"
        case .newRoleCohort: return "Cohort"
        case .newRoleCohortPlaceholder: return "Choose a cohort"
        case .newRoleValidUntil: return "Valid until"
        case .newRoleValidUntilPlaceholder: return "yyyy-mm-dd"
        case .newRolePreviewHeading: return "What the group signs"
        case .newRoleSubmit: return "Approve and give role"
        case .newRoleCancel: return "Cancel"
        }
    }
}

/// Why a message table was refused. The code is the table's key, and is
/// carried only when it is one of `GroupMessageCode`.
public enum GroupMessageTableError: Error, Equatable, Sendable {
    case unknownCode
    case emptySentence(GroupMessageCode)
    case sentenceTooLong(GroupMessageCode)
    case unprintableCharacter(GroupMessageCode)
    /// A `{` or `}` that is not part of a placeholder the code has.
    case unknownPlaceholder(GroupMessageCode)
    case invalidDatePattern(GroupMessageCode)
    /// The sentence leaves out a `{name}` its code must use.
    case missingPlaceholder(GroupMessageCode)
    /// A software-key note too short to tell anybody anything.
    case sentenceTooShort(GroupMessageCode)

    public var reasonCode: String {
        switch self {
        case .unknownCode: return "unknown_message_code"
        case .emptySentence: return "empty_sentence"
        case .sentenceTooLong: return "sentence_too_long"
        case .unprintableCharacter: return "unprintable_character"
        case .unknownPlaceholder: return "unknown_placeholder"
        case .invalidDatePattern: return "invalid_date_pattern"
        case .missingPlaceholder: return "missing_placeholder"
        case .sentenceTooShort: return "sentence_too_short"
        }
    }
}

/// Code to sentence for one group. It holds only what the group words
/// differently; every other code is said in neutral English.
///
/// On the wire it is one JSON object, code to sentence. Decoding validates.
public struct GroupMessageTable: Equatable, Sendable, Codable {
    /// In Unicode scalars (code points).
    public static let maximumSentenceLength = 400
    public static let maximumSeparatorLength = 8
    /// The software-key note holds at least this many letters. That does not
    /// make it true; it keeps a group from wording it as a full stop.
    public static let minimumKeyNoteLetters = 8
    /// The table CellBase ships: every code in neutral English.
    public static let neutralEnglish = GroupMessageTable()

    /// What this group words differently.
    public let sentences: [GroupMessageCode: String]

    public init() {
        self.sentences = [:]
    }

    public init(validating sentences: [String: String]) throws {
        var checked: [GroupMessageCode: String] = [:]
        for (key, sentence) in sentences {
            guard let code = GroupMessageCode(rawValue: key) else {
                throw GroupMessageTableError.unknownCode
            }
            try Self.validate(sentence, for: code)
            checked[code] = sentence
        }
        self.sentences = checked
    }

    /// The pattern for `code`, with its `{placeholders}` still in it. The
    /// date field's hint the group does not word is its own date pattern.
    public func pattern(for code: GroupMessageCode) -> String {
        if let own = sentences[code] {
            return own
        }
        if code == .newRoleValidUntilPlaceholder {
            return pattern(for: .dateFormat).lowercased()
        }
        return code.neutralEnglish
    }

    /// What a surface calls what decides `actionClass`: the group's word for
    /// it, whichever rule covers the class. Empty for a class without one;
    /// a rule id is never shown.
    public func ruleName(forActionClass actionClass: String) -> String {
        GroupMessageCode.rule(forActionClass: actionClass).map { sentence($0) } ?? ""
    }

    /// The sentence for `code`. Each `{name}` the code has is replaced by its
    /// value, once: a value is never read as a pattern. A name with no value
    /// is replaced by nothing.
    public func sentence(_ code: GroupMessageCode, _ values: [String: String] = [:]) -> String {
        var out = ""
        for part in Self.parts(of: pattern(for: code)) {
            switch part {
            case .text(let text): out += text
            case .placeholder(let name): out += values[name] ?? ""
            case .stray(let text): out += text
            }
        }
        return out
    }

    private enum Part {
        case text(String)
        case placeholder(String)
        /// A brace outside a placeholder.
        case stray(String)
    }

    private static func parts(of pattern: String) -> [Part] {
        var parts: [Part] = []
        var text = ""
        var rest = Substring(pattern)
        while let open = rest.firstIndex(where: { $0 == "{" || $0 == "}" }) {
            text += rest[..<open]
            let after = rest.index(after: open)
            if rest[open] == "{",
               let close = rest[after...].firstIndex(where: { $0 == "{" || $0 == "}" }),
               rest[close] == "}",
               close > after {
                if text.isEmpty == false {
                    parts.append(.text(text))
                    text = ""
                }
                parts.append(.placeholder(String(rest[after..<close])))
                rest = rest[rest.index(after: close)...]
            } else {
                if text.isEmpty == false {
                    parts.append(.text(text))
                    text = ""
                }
                parts.append(.stray(String(rest[open])))
                rest = rest[after...]
            }
        }
        text += rest
        if text.isEmpty == false {
            parts.append(.text(text))
        }
        return parts
    }

    private static func validate(_ sentence: String, for code: GroupMessageCode) throws {
        if code.isSeparator {
            // White space is what most separators are made of.
            guard sentence.isEmpty == false else {
                throw GroupMessageTableError.emptySentence(code)
            }
            guard GroupNameRules.length(sentence) <= maximumSeparatorLength else {
                throw GroupMessageTableError.sentenceTooLong(code)
            }
            guard GroupNameRules.hasUnprintable(sentence) == false else {
                throw GroupMessageTableError.unprintableCharacter(code)
            }
            guard sentence.contains("{") == false, sentence.contains("}") == false else {
                throw GroupMessageTableError.unknownPlaceholder(code)
            }
            return
        }
        guard sentence.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw GroupMessageTableError.emptySentence(code)
        }
        guard GroupNameRules.length(sentence) <= maximumSentenceLength else {
            throw GroupMessageTableError.sentenceTooLong(code)
        }
        guard GroupNameRules.hasUnprintableInDisplayText(sentence) == false else {
            throw GroupMessageTableError.unprintableCharacter(code)
        }
        if code.isDatePattern {
            let withTime = code == .dayMonthTimeFormat
            let allowed = Set(withTime ? "dMy.-/ Hm:" : "dMy.-/ ")
            let needed: [Character] = withTime ? ["d", "M", "H", "m"] : ["d", "M"]
            guard sentence.unicodeScalars.allSatisfy({ allowed.contains(Character($0)) }),
                  needed.allSatisfy(sentence.contains) else {
                throw GroupMessageTableError.invalidDatePattern(code)
            }
            return
        }
        let allowed = code.placeholders
        var used = Set<String>()
        for part in parts(of: sentence) {
            switch part {
            case .text:
                continue
            case .placeholder(let name):
                guard allowed.contains(name) else {
                    throw GroupMessageTableError.unknownPlaceholder(code)
                }
                used.insert(name)
            case .stray:
                throw GroupMessageTableError.unknownPlaceholder(code)
            }
        }
        guard code.requiredPlaceholders.isSubset(of: used) else {
            throw GroupMessageTableError.missingPlaceholder(code)
        }
        if code == .keyNoteSoftware {
            let letters = sentence.unicodeScalars.filter { $0.properties.isAlphabetic }.count
            guard letters >= minimumKeyNoteLetters else {
                throw GroupMessageTableError.sentenceTooShort(code)
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode([String: String].self)
        do {
            try self.init(validating: raw)
        } catch let error as GroupMessageTableError {
            throw Swift.DecodingError.dataCorruptedError(in: container, debugDescription: error.reasonCode)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Dictionary(uniqueKeysWithValues: sentences.map { ($0.key.rawValue, $0.value) }))
    }
}
