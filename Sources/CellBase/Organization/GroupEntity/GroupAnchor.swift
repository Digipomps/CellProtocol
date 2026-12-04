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

    /// Suffix of the membership cell's name: the group cell's name and
    /// this. The name is derived, so it is in no definition and no hash.
    public static let membershipSuffix = "-membership"

    /// The name of the group's membership cell, where moderators act. It
    /// is registered only while no other cell holds it.
    public var membership: String { group + Self.membershipSuffix }

    public var groupEndpoint: String { Self.endpoint(forCellNamed: group) }
    public var membershipEndpoint: String { Self.endpoint(forCellNamed: membership) }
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
/// the plain ones), lower case, upper case and lower case again with the full
/// Unicode mappings (so "ß", "ẞ" and "SS" all become "ss"), final sigma
/// written as sigma,
/// NFKC once more, the three joiners a name may hold (`GroupNameRules.joiners`)
/// taken out, then every run of white space becomes one space and the ends
/// are trimmed. It is not a defence against look-alike letters from other
/// scripts.
public enum GroupNameFolding {
    public static func fold(_ displayName: String) -> String {
        // Lower case alone leaves "ß" beside "ss", and upper case alone
        // leaves a capital sharp s. The three steps use only the
        // per-character mappings, which every runtime has.
        var text = displayName.precomposedStringWithCompatibilityMapping.lowercased().uppercased().lowercased()
        // Lower-casing writes a word-final sigma differently in some runtimes
        // and not in others. One form here, so every runtime agrees.
        text = text.replacingOccurrences(of: "\u{03C2}", with: "\u{03C3}")
        text = text.precomposedStringWithCompatibilityMapping
        var words: [String] = []
        var word = String.UnicodeScalarView()
        for scalar in text.unicodeScalars where GroupNameRules.joiners.contains(scalar.value) == false {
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

/// The rules every text of a group is held to. They are written so that the
/// verdict does not depend on which Unicode version a runtime carries: a
/// length is a number of Unicode scalars (code points), the characters that
/// show nothing are listed here, and a character newer than
/// `maximumUnicodeAge` is refused by every runtime, also one that knows it.
enum GroupNameRules {
    /// A character assigned after this Unicode version is refused.
    static let maximumUnicodeAge = (major: 15, minor: 0)

    /// Zero width non-joiner, zero width joiner and the emoji variation
    /// selector. Text a person reads may hold them inside a word: Persian and
    /// several Indic scripts are not written without the first two. An
    /// identifier never holds one, and a display name is compared without.
    static let joiners: Set<UInt32> = [0x200C, 0x200D, 0xFE0F]

    /// Characters that show nothing: Unicode's Default_Ignorable_Code_Point
    /// as of `maximumUnicodeAge`, and the blank Braille pattern. Listed, not
    /// read from the runtime, so that every runtime refuses the same ones.
    static let invisibleRanges: [ClosedRange<UInt32>] = [
        0x00AD...0x00AD, 0x034F...0x034F, 0x061C...0x061C, 0x115F...0x1160,
        0x17B4...0x17B5, 0x180B...0x180F, 0x200B...0x200F, 0x202A...0x202E,
        0x2060...0x206F, 0x2800...0x2800, 0x3164...0x3164, 0xFE00...0xFE0F,
        0xFEFF...0xFEFF, 0xFFA0...0xFFA0, 0xFFF0...0xFFF8, 0x1BCA0...0x1BCA3,
        0x1D173...0x1D17A, 0xE0000...0xE0FFF,
    ]

    static func isLowercaseLetterOrDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || isDigit(scalar)
    }

    static func isLetter(_ scalar: Unicode.Scalar) -> Bool {
        ("a"..."z").contains(scalar) || ("A"..."Z").contains(scalar)
    }

    static func isDigit(_ scalar: Unicode.Scalar) -> Bool {
        ("0"..."9").contains(scalar)
    }

    /// The length every limit is stated in: Unicode scalars. Not characters
    /// as a reader counts them: any number of combining marks make one such
    /// character, so that count bounds nothing.
    static func length(_ text: String) -> Int {
        text.unicodeScalars.count
    }

    /// True for a control character, a line or paragraph separator, a
    /// character that changes text direction, one that shows nothing, one no
    /// font can have (private use, unassigned) and one newer than
    /// `maximumUnicodeAge`.
    static func isUnprintable(_ scalar: Unicode.Scalar) -> Bool {
        let properties = scalar.properties
        switch properties.generalCategory {
        case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
            return true
        default:
            break
        }
        guard let age = properties.age,
              (age.major, age.minor) <= (maximumUnicodeAge.major, maximumUnicodeAge.minor) else {
            return true
        }
        return invisibleRanges.contains { $0.contains(scalar.value) }
    }

    /// For an identifier (a role id, a credential type, a key's uuid): true
    /// when the text holds any character `isUnprintable` names.
    static func hasUnprintable(_ text: String) -> Bool {
        text.unicodeScalars.contains(where: isUnprintable)
    }

    /// For text a person reads (a display name, a role label, a sentence):
    /// as `hasUnprintable`, except that a joiner is let through where it
    /// joins: not first, not after white space and not twice in a row.
    static func hasUnprintableInDisplayText(_ text: String) -> Bool {
        var previous: Unicode.Scalar?
        for scalar in text.unicodeScalars {
            if joiners.contains(scalar.value) {
                guard let previous, previous != scalar, previous.properties.isWhitespace == false else {
                    return true
                }
            } else if isUnprintable(scalar) {
                return true
            }
            previous = scalar
        }
        return false
    }
}
