// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// A group cell answers with sentences a surface binds to as they are, and the
// group's owner surface shows words of its own. Both are data: each has a
// code, and a group's definition may carry its own wording for any of them.
// One table per group holds both, so the words on a group's surface are the
// words its definition declares. CellBase ships one neutral English table and
// no other sentence.
//
// What an approver is shown about what is decided is not in this table: the
// names of action classes and templates, role labels and the text of a signed
// summary come from the group's role catalogue and from the labels CellBase
// ships (`GroupLabels`), so the node operator, who writes this table, cannot
// change them (iteration 6, localized-labels).

/// The sentences a group cell can say. The raw value is the code a state
/// carries next to the rendered sentence, and the key a definition file uses.
public enum GroupMessageCode: String, CaseIterable, Sendable, Codable {
    /// Said whenever the group key is held in software. Never empty, and
    /// never shorter than `GroupMessageTable.minimumKeyNoteLetters` letters.
    case keyNoteSoftware = "key.note.software"

    case requiresOne = "requires.one"
    case requiresTwo = "requires.two"
    case requiresThree = "requires.three"
    case requiresCount = "requires.count"
    case requiresAll = "requires.all"
    /// `requires.all` on a proposal's rule line when the group has one owner
    /// and that owner is the one reading it. A group that words
    /// `requires.all` and not this says its own `requires.all`.
    case requiresAllOnlyYou = "requires.all-only-you"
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

    case roleValidUntil = "role.valid-until"
    case roleGivenBy = "role.given-by"
    case identityShort = "identity.short"
    case holderUnknown = "holder.unknown"
    case roleStatusActive = "role.status.active"
    case roleStatusRevoked = "role.status.revoked"
    /// A revoked role's status with the day it was revoked. A group that
    /// words `role.status.revoked` and not this says its own words for that.
    case roleStatusRevokedOn = "role.status.revoked-on"
    /// Who approved the revocation of a role, in place of who gave it.
    case roleRevokedBy = "role.revoked-by"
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
    /// A proposal to admit a member, and one to remove a member.
    case proposalTitleMembershipAdmit = "proposal.title.membership-admit"
    case proposalTitleMembershipRevoke = "proposal.title.membership-revoke"
    /// A policy change that only adds owners, or only removes owners, or
    /// only switches the ownership agreement. A group that words
    /// `proposal.title.policy-amend-version` and not these says that.
    case proposalTitleOwnerAdd = "proposal.title.owner-add"
    case proposalTitleOwnerRemove = "proposal.title.owner-remove"
    case proposalTitleAgreement = "proposal.title.agreement"
    case proposalExpires = "proposal.expires"
    /// `{rule}` is the name of the proposal's action class, from the labels
    /// CellBase ships; a rule id is never shown.
    case proposalRule = "proposal.rule"
    /// The rule line of a proposal nobody has approved yet. A group that
    /// words `proposal.rule` and not this says its own `proposal.rule`, with
    /// `{approved}` 0.
    case proposalRuleNoneApproved = "proposal.rule.none-approved"

    case journalCreated = "journal.created"
    case journalApproved = "journal.approved"
    case journalRejected = "journal.rejected"
    case journalExpired = "journal.expired"
    case journalFailed = "journal.failed"
    /// The first line of the journal: the group's first policy, and its
    /// owners. `journal.genesis-one-owner` when there is one.
    case journalGenesis = "journal.genesis"
    case journalGenesisOneOwner = "journal.genesis-one-owner"
    /// One line per decision the vault signed, with who approved it.
    case journalRoleIssued = "journal.role-issued"
    case journalRoleRevoked = "journal.role-revoked"
    case journalPolicyAmended = "journal.policy-amended"
    /// A signed decision the lines above do not cover, as its summary.
    case journalSigned = "journal.signed"

    case recipientNotFound = "recipient.not-found"
    case recipientResolved = "recipient.resolved"
    /// `recipient.resolved` when the host's directory says the recipient has
    /// accepted the invitation the reference names.
    case recipientResolvedAccepted = "recipient.resolved-accepted"
    /// `recipient.resolved` and `recipient.resolved-accepted` for a
    /// recipient whose descriptor has no display name: by their identity
    /// suffix alone. A group that words `identity.short` and not this says
    /// that.
    case recipientResolvedUnnamed = "recipient.resolved-unnamed"
    case recipientResolvedUnnamedAccepted = "recipient.resolved-unnamed-accepted"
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

    // What a holder is told about the roles the group gave them
    // (`credentials.mine`, its `state`).
    case myRoleStatusValid = "my-role.status.valid"
    case myRoleIssuer = "my-role.issuer"
    case myRoleIssuerRevoked = "my-role.issuer-revoked"
    case myRoleValidity = "my-role.validity"
    case myRoleValidityCohort = "my-role.validity-cohort"
    case myRoleValidityRevoked = "my-role.validity-revoked"
    case myRoleValidityRevokedCohort = "my-role.validity-revoked-cohort"
    case myRoleRevokedNote = "my-role.revoked-note"

    // The words of the holder's surface «Mine roller»
    // (`GroupSurfaceConfiguration`, surface `my-roles`): each is shown once.
    case myRolesTitle = "my-roles.title"
    case myRolesAbout = "my-roles.about"
    case myRolesRevokedHeading = "my-roles.revoked.heading"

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
        case .myRolesTitle, .myRolesAbout, .myRolesRevokedHeading:
            return .myRoles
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
        case .ownerSince, .roleValidUntil, .proposalExpires, .roleStatusRevokedOn: return ["date"]
        case .roleGivenBy, .roleRevokedBy: return ["names"]
        case .proposalTitleOwnerAdd, .proposalTitleOwnerRemove: return ["names", "version"]
        case .proposalTitleAgreement: return ["template", "version"]
        case .journalGenesis: return ["version", "names"]
        case .journalGenesisOneOwner: return ["version", "name"]
        case .journalRoleIssued, .journalRoleRevoked: return ["role", "holder", "names"]
        case .journalPolicyAmended: return ["version", "changes", "names"]
        case .journalSigned: return ["summary", "names"]
        case .recipientResolvedAccepted: return ["label", "suffix"]
        case .recipientResolvedUnnamed, .recipientResolvedUnnamedAccepted: return ["suffix"]
        case .myRoleIssuer, .myRoleIssuerRevoked: return ["group", "names"]
        case .myRoleValidity, .myRoleValidityRevoked: return ["date"]
        case .myRoleValidityCohort, .myRoleValidityRevokedCohort: return ["cohort", "date"]
        case .myRoleRevokedNote: return ["group", "role", "date"]
        case .identityShort: return ["suffix"]
        case .proposalTitlePolicyAmendVersion: return ["version"]
        case .proposalRule: return ["rule", "requires", "approved"]
        case .proposalRuleNoneApproved: return ["rule", "requires"]
        case .journalCreated, .journalExpired, .journalFailed: return ["summary"]
        case .journalApproved, .journalRejected: return ["actor", "summary"]
        case .recipientResolved: return ["label", "suffix"]
        case .newRolePreview: return ["group", "who", "role", "date"]
        case .newRolePreviewCohort: return ["group", "who", "role", "cohort", "date"]
        case .ownerTitle, .newRoleTitle: return ["group"]
        case .newRoleRule: return ["rule", "requires"]
        case .rolesCountMany: return ["count"]
        case .rolesCountWithRevoked: return ["active", "count"]
        default: return []
        }
    }

    /// The names a sentence for this code must use. A group words a sentence
    /// as it likes, but it does not leave out what the sentence is there to
    /// say: who gets which role, which rule decides, how many. Everything
    /// the code has, except the group's own name in the two previews and the
    /// two surface titles, and the name of the action class on a proposal's
    /// rule line, which stands under the proposal's title (approved v2
    /// skeleton: «Krever alle eiere, det er bare deg nå.»).
    public var requiredPlaceholders: Set<String> {
        switch self {
        case .newRolePreview, .newRolePreviewCohort, .ownerTitle, .newRoleTitle, .myRoleIssuer, .myRoleIssuerRevoked,
             .myRoleRevokedNote:
            return placeholders.subtracting(["group"])
        case .proposalRule, .proposalRuleNoneApproved:
            return placeholders.subtracting(["rule"])
        default: return placeholders
        }
    }

    /// The code whose words a group's table uses for this one when it words
    /// that and not this.
    public var unwordedFallsBackTo: GroupMessageCode? {
        switch self {
        case .requiresAllOnlyYou: return .requiresAll
        case .proposalRuleNoneApproved: return .proposalRule
        case .roleStatusRevokedOn: return .roleStatusRevoked
        case .proposalTitleOwnerAdd, .proposalTitleOwnerRemove, .proposalTitleAgreement:
            return .proposalTitlePolicyAmendVersion
        case .journalGenesisOneOwner: return .journalGenesis
        case .recipientResolvedAccepted: return .recipientResolved
        case .recipientResolvedUnnamed: return .identityShort
        case .recipientResolvedUnnamedAccepted: return .recipientResolvedUnnamed
        default: return nil
        }
    }

    /// True for the codes whose text is a date pattern.
    public var isDatePattern: Bool {
        self == .dateFormat || self == .dayMonthFormat || self == .dayMonthTimeFormat
    }

    /// True for the codes whose text stands between two others.
    public var isSeparator: Bool { self == .detailSeparator || self == .nameSeparator }

    /// The sentence CellBase ships.
    public var neutralEnglish: String {
        switch self {
        case .keyNoteSoftware: return "Test key: the group key is held in software on this node."
        case .requiresOne: return "one owner"
        case .requiresTwo: return "two owners"
        case .requiresThree: return "three owners"
        case .requiresCount: return "{count} owners"
        case .requiresAll: return "all owners"
        case .requiresAllOnlyYou: return "all owners, which is only you now"
        case .requiresUnknown: return "unknown"
        case .requiresModeratorOne: return "one moderator"
        case .requiresModeratorCount: return "{count} moderators"
        case .requiresBoth: return "{first} and {second}"
        case .requiresEither: return "{first}, or {second}"
        case .policyLabel: return "Policy v{version} · since {date}"
        case .ownerSince: return "owner since {date}"
        case .roleValidUntil: return "valid until {date}"
        case .roleGivenBy: return "given by {names}"
        case .identityShort: return "identity …{suffix}"
        case .holderUnknown: return "unknown"
        case .roleStatusActive: return "active"
        case .roleStatusRevoked: return "revoked"
        case .roleStatusRevokedOn: return "revoked {date}"
        case .roleRevokedBy: return "revoked by {names}"
        case .rolesCountOne: return "1 active"
        case .rolesCountMany: return "{count} active"
        case .rolesCountWithRevoked: return "{active}, {count} revoked"
        case .proposalTitleRoleIssue: return "Give role"
        case .proposalTitleRoleRevoke: return "Revoke role"
        case .proposalTitlePolicyAmend: return "Change policy"
        case .proposalTitlePolicyAmendVersion: return "Change policy (v{version})"
        case .proposalTitleCatalogue: return "Change role catalogue"
        case .proposalTitleMembershipAdmit: return "Admit member"
        case .proposalTitleMembershipRevoke: return "Remove member"
        case .proposalTitleOwnerAdd: return "Add {names} as owner (policy v{version})"
        case .proposalTitleOwnerRemove: return "Remove {names} as owner (policy v{version})"
        case .proposalTitleAgreement: return "Switch the ownership agreement to “{template}” (policy v{version})"
        case .proposalExpires: return "Expires {date}."
        case .proposalRule: return "{rule}: needs {requires}. {approved} approved."
        case .proposalRuleNoneApproved: return "{rule}: needs {requires}. Nobody has approved yet."
        case .journalCreated: return "Proposal: {summary}"
        case .journalApproved: return "Approved by {actor}: {summary}"
        case .journalRejected: return "Rejected by {actor}: {summary}"
        case .journalExpired: return "Expired: {summary}"
        case .journalFailed: return "Not signed: {summary}"
        case .journalGenesis: return "Group created with policy v{version} (owners {names})"
        case .journalGenesisOneOwner: return "Group created with policy v{version} ({name} the only owner)"
        case .journalRoleIssued: return "Role “{role}” given to {holder}, approved by {names}"
        case .journalRoleRevoked: return "Role “{role}” revoked for {holder}, approved by {names}"
        case .journalPolicyAmended: return "Policy v{version}: {changes} Approved by {names}."
        case .journalSigned: return "{summary} Approved by {names}."
        case .recipientNotFound: return "No recipient found for this reference."
        case .recipientResolved: return "{label} (identity …{suffix})"
        case .recipientResolvedAccepted: return "{label} (identity …{suffix}), has accepted the invitation"
        case .recipientResolvedUnnamed: return "identity …{suffix}"
        case .recipientResolvedUnnamedAccepted: return "identity …{suffix}, has accepted the invitation"
        case .newRolePreview:
            return "{group} confirms that {who} is {role}, valid until {date}. The credential can be revoked."
        case .newRolePreviewCohort:
            return "{group} confirms that {who} is {role} in the cohort {cohort}, valid until {date}. The credential can be revoked."
        case .newRoleRule:
            return "{rule}: needs {requires}. You approve with a passkey, and the vault signs."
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
        case .newRoleRecipient: return "Recipient (identity)"
        case .newRoleRecipientPlaceholder: return "Identity id"
        case .newRoleRole: return "Role"
        case .newRoleRolePlaceholder: return "Choose a role"
        case .newRoleCohort: return "Cohort"
        case .newRoleCohortPlaceholder: return "Choose a cohort"
        case .newRoleValidUntil: return "Valid until"
        case .newRoleValidUntilPlaceholder: return "yyyy-mm-dd"
        case .newRolePreviewHeading: return "What the group signs"
        case .newRoleSubmit: return "Approve and give role"
        case .newRoleCancel: return "Cancel"
        case .myRoleStatusValid: return "valid"
        case .myRoleIssuer: return "Issued by {group}, approved by {names}"
        case .myRoleIssuerRevoked: return "Issued by {group}, revoked by {names}"
        case .myRoleValidity: return "Valid until {date}"
        case .myRoleValidityCohort: return "Cohort {cohort} · valid until {date}"
        case .myRoleValidityRevoked: return "Was valid until {date}"
        case .myRoleValidityRevokedCohort: return "Cohort {cohort} · was valid until {date}"
        case .myRoleRevokedNote:
            return "{group} revoked the role “{role}” on {date}. Cells that required it no longer let you in. Ask one of the owners if this is wrong."
        case .myRolesTitle: return "My roles"
        case .myRolesAbout: return "Roles are proofs other cells can check. They give no access to your data."
        case .myRolesRevokedHeading: return "The role has been revoked"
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
    /// date field's hint the group does not word is its own date pattern. A
    /// narrower code the group does not word, when it words the code it
    /// narrows, is said with the group's own words for that code, so a group
    /// worded before the narrower code existed is never shown English in the
    /// middle of its own language.
    public func pattern(for code: GroupMessageCode) -> String {
        if let own = sentences[code] {
            return own
        }
        if code == .newRoleValidUntilPlaceholder {
            return pattern(for: .dateFormat).lowercased()
        }
        if let wider = code.unwordedFallsBackTo, sentences[wider] != nil {
            return pattern(for: wider)
        }
        return code.neutralEnglish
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
