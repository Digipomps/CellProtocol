// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// purpose://candidate.informasjonssystemer-gruppeentitet.localized-labels
// purpose://candidate.informasjonssystemer-gruppeentitet.approve
//
// What an approver signs over (`payloadSummary`, inside the proposal hash)
// is language neutral: a code with ids and arguments, never a sentence. The
// vault derives it from the payload alone and checks it again before it
// signs, as before. Names are put in only when it is shown, in the
// approver's language, with a short fingerprint of the summary
// (`GroupSummaryText`). A new translation or a renamed role changes neither
// the proposal hash nor a policy hash.
//
// Wire: the canonical JSON (`CanonicalPayloadEncoder`) of
// `{"args":{name: string | [string]},"code":code}`. Python and Go build the
// same bytes.

/// A summary as a code with its arguments.
public struct OrganizationSummary: Codable, Equatable, Sendable {
    /// The codes a summary may carry.
    public enum Code: String, CaseIterable, Sendable {
        /// A role or membership credential: `group`, `holder`, `role`,
        /// `validUntil`, and `cohort`, `admittedVia` when it has them.
        case roleIssue = "summary.role-issue"
        /// A status list that revokes: `group`, `count`, `sequence`, and
        /// `credentials` (the newly revoked ids, sorted).
        case roleRevoke = "summary.role-revoke"
        /// The empty status list the vault signs at genesis. No arguments.
        case statusListGenesis = "summary.status-list-genesis"
        /// A policy amendment; see `GovernancePolicyAmendment.summary`.
        case policyAmend = "summary.policy-amend"
        /// A closed role catalogue: `version`, `roles` (ids in catalogue order).
        case catalogue = "summary.catalogue"
        /// An open role catalogue: `version`.
        case catalogueOpen = "summary.catalogue-open"
    }

    /// One argument: an id, a number written out, or a list of ids.
    public enum Argument: Codable, Equatable, Sendable {
        case text(String)
        case list([String])

        public init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            if let text = try? container.decode(String.self) {
                self = .text(text)
            } else {
                self = .list(try container.decode([String].self))
            }
        }

        public func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case .text(let text): try container.encode(text)
            case .list(let list): try container.encode(list)
            }
        }

        public var text: String? {
            if case .text(let text) = self { return text }
            return nil
        }

        public var list: [String]? {
            if case .list(let list) = self { return list }
            return nil
        }
    }

    public var code: String
    public var args: [String: Argument]

    public init(code: Code, args: [String: Argument] = [:]) {
        self.code = code.rawValue
        self.args = args
    }

    /// The string a proposal carries as its `payloadSummary`.
    public func encoded() -> String {
        // Strings and lists of strings always encode.
        let data = (try? CanonicalPayloadEncoder.data(for: self)) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// The summary a `payloadSummary` carries, or nil for one that is not a
    /// summary of this format (or not one of its codes).
    public static func decode(_ payloadSummary: String) -> OrganizationSummary? {
        guard let summary = try? JSONDecoder().decode(OrganizationSummary.self, from: Data(payloadSummary.utf8)),
              Code(rawValue: summary.code) != nil,
              summary.encoded() == payloadSummary else {
            return nil
        }
        return summary
    }

    public func text(_ name: String) -> String? { args[name]?.text }
    public func list(_ name: String) -> [String] { args[name]?.list ?? [] }
}
