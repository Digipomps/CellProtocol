// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// A group entity is data. These are the two values that name one: its anchor
// (the stable reference every hash and identity context is built from) and the
// names of its two cells. Both validate when they are built and when they are
// decoded, so no other code has to ask whether a name is well formed.

/// Why an anchor or a pair of cell names was refused. No case carries the
/// refused text.
public enum GroupNameError: Error, Equatable, Sendable {
    case invalidAnchor
    case invalidCellName
    case cellNamesCollide
    case reservedCellName

    public var reasonCode: String {
        switch self {
        case .invalidAnchor: return "invalid_anchor"
        case .invalidCellName: return "invalid_cell_name"
        case .cellNamesCollide: return "cell_names_collide"
        case .reservedCellName: return "reserved_cell_name"
        }
    }
}

/// The stable reference of one group: `entity:<slug>`.
///
/// The slug is 3 to 48 characters of `a-z`, `0-9` and `-`, and starts and ends
/// with a letter or a digit. On the wire an anchor is one JSON string.
public struct GroupAnchor: Hashable, Sendable, Codable {
    public static let prefix = "entity:"
    /// Slugs of groups created at runtime start with this. It is reserved for
    /// them: a node owner who declares a group does not choose such a slug.
    public static let runtimeSlugPrefix = "g-"
    public static let custodianContextSuffix = ":custodian"
    public static let slugLengths = 3...48

    public let id: String

    public init(validating id: String) throws {
        guard id.hasPrefix(Self.prefix) else { throw GroupNameError.invalidAnchor }
        let slug = id.dropFirst(Self.prefix.count)
        guard Self.isValidSlug(slug) else { throw GroupNameError.invalidAnchor }
        self.id = id
    }

    /// The anchor of the group with this slug.
    public init(slug: String) throws {
        try self.init(validating: Self.prefix + slug)
    }

    public static func isValidSlug<S: StringProtocol>(_ slug: S) -> Bool {
        let scalars = Array(slug.unicodeScalars)
        guard slugLengths.contains(scalars.count),
              let first = scalars.first, let last = scalars.last,
              GroupNameRules.isLowercaseLetterOrDigit(first),
              GroupNameRules.isLowercaseLetterOrDigit(last) else {
            return false
        }
        return scalars.allSatisfy { GroupNameRules.isLowercaseLetterOrDigit($0) || $0 == "-" }
    }

    public var slug: String { String(id.dropFirst(Self.prefix.count)) }

    /// True for an anchor in the range reserved for groups created at runtime.
    public var isRuntimeCreated: Bool { slug.hasPrefix(Self.runtimeSlugPrefix) }

    /// Identity context of the identity that owns both cells.
    public var ownerContext: String { id }

    /// Identity context of the key the vault signs with. That identity never
    /// owns a cell and is never a requester.
    public var custodianContext: String { id + Self.custodianContextSuffix }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
        do {
            try self.init(validating: raw)
        } catch {
            throw Swift.DecodingError.dataCorruptedError(in: container, debugDescription: "invalid_anchor")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(id)
    }
}

/// The names of a group's two cells. Each is the last part of a `cell:///`
/// endpoint.
///
/// A name is 3 to 64 ASCII characters: a letter first, then letters, digits,
/// `-` or `_`. The two names differ, also when case is ignored, and neither
/// is a name CellBase keeps for a node-level cell.
public struct GroupNames: Equatable, Sendable, Codable {
    public static let nameLengths = 3...64
    public static let derivedGroupPrefix = "Group-"
    public static let derivedVaultPrefix = "GroupVault-"
    /// The node's group directory cell.
    public static let directoryCellName = "Groups"
    /// Lower-cased. A group cell may not take one of these.
    public static let reservedCellNames: Set<String> = [directoryCellName.lowercased()]

    public let group: String
    public let vault: String

    /// `Group-<slug>` and `GroupVault-<slug>`.
    public init(derivedFrom anchor: GroupAnchor) {
        self.group = Self.derivedGroupPrefix + anchor.slug
        self.vault = Self.derivedVaultPrefix + anchor.slug
    }

    public init(validatingGroup group: String, vault: String) throws {
        guard Self.isValidCellName(group), Self.isValidCellName(vault) else {
            throw GroupNameError.invalidCellName
        }
        guard Self.folded(group) != Self.folded(vault) else {
            throw GroupNameError.cellNamesCollide
        }
        guard isReservedCellName(group) == false, isReservedCellName(vault) == false else {
            throw GroupNameError.reservedCellName
        }
        self.group = group
        self.vault = vault
    }

    public static func isValidCellName(_ name: String) -> Bool {
        let scalars = Array(name.unicodeScalars)
        guard nameLengths.contains(scalars.count),
              let first = scalars.first,
              GroupNameRules.isLetter(first) else {
            return false
        }
        return scalars.allSatisfy {
            GroupNameRules.isLetter($0) || GroupNameRules.isDigit($0) || $0 == "-" || $0 == "_"
        }
    }

    /// The form two cell names are compared in. Storage on some platforms
    /// does not tell `Group-A` from `group-a`, so neither does this.
    public static func folded(_ name: String) -> String { name.lowercased() }

    public var groupEndpoint: String { Self.endpoint(forCellNamed: group) }
    public var vaultEndpoint: String { Self.endpoint(forCellNamed: vault) }

    public static func endpoint(forCellNamed name: String) -> String { "cell:///" + name }

    /// Both names, folded: what another group's names are compared with.
    public var foldedNames: Set<String> { [Self.folded(group), Self.folded(vault)] }

    private enum CodingKeys: String, CodingKey {
        case group
        case vault
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let group = try container.decode(String.self, forKey: .group)
        let vault = try container.decode(String.self, forKey: .vault)
        do {
            try self.init(validatingGroup: group, vault: vault)
        } catch let error as GroupNameError {
            throw Swift.DecodingError.dataCorruptedError(
                forKey: .group, in: container, debugDescription: error.reasonCode)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(group, forKey: .group)
        try container.encode(vault, forKey: .vault)
    }
}

private func isReservedCellName(_ name: String) -> Bool {
    GroupNames.reservedCellNames.contains(GroupNames.folded(name))
}

/// How a group's display name is compared with another group's, so that two
/// groups on one node cannot carry names a reader takes for the same.
///
/// The fold is: Unicode NFKC (full-width and other compatibility forms become
/// the plain ones), lower case, final sigma written as sigma, NFKC once more,
/// then every run of white space becomes one space and the ends are trimmed.
/// It is not a defence against look-alike letters from other scripts.
public enum GroupNameFolding {
    public static func fold(_ displayName: String) -> String {
        var text = displayName.precomposedStringWithCompatibilityMapping.lowercased()
        // Lower-casing writes a word-final sigma differently in some runtimes
        // and not in others. One form here, so every runtime agrees.
        text = text.replacingOccurrences(of: "\u{03C2}", with: "\u{03C3}")
        text = text.precomposedStringWithCompatibilityMapping
        var words: [String] = []
        var word = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if scalar.properties.isWhitespace {
                if word.isEmpty == false {
                    words.append(String(word))
                    word = String.UnicodeScalarView()
                }
            } else {
                word.append(scalar)
            }
        }
        if word.isEmpty == false {
            words.append(String(word))
        }
        return words.joined(separator: " ")
    }
}

enum GroupNameRules {
    static func isLowercaseLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || isDigit(scalar)
    }

    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar)
    }

    /// True when the text holds a control character, a line or paragraph
    /// separator or a character that changes text direction.
    static func hasUnprintable(_ text: String) -> Bool {
        text.unicodeScalars.contains { scalar in
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                return true
            default:
                return false
            }
        }
    }
}
