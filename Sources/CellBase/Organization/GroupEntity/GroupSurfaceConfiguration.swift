// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The owner surface of a group: the approved skeletons, the same for every
// group. What differs between two groups is the cell the surface references
// and the words it shows. The cell is the group's own, by its `GroupNames`;
// the words come from a `GroupSurfaceText` the host gives, and CellBase ships
// only the neutral English one. No group's name and no other sentence is in
// this file.

/// The words of the owner surface. The raw value is the key a surface text
/// file uses.
public enum GroupSurfaceTextCode: String, CaseIterable, Sendable, Codable {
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
    case newRoleValidUntilPlaceholder = "new-role.valid-until.placeholder"
    case newRolePreviewHeading = "new-role.preview.heading"
    case newRoleSubmit = "new-role.submit"
    case newRoleCancel = "new-role.cancel"

    /// The one name any text may use: `{group}`, the group's display name.
    /// No text must use it.
    public static let groupPlaceholder = "group"

    /// The surface this text is shown on.
    public var surface: GroupSurface {
        rawValue.hasPrefix("owner.") ? .owner : .newRole
    }

    /// The text CellBase ships.
    public var neutralEnglish: String {
        switch self {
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

/// Why a surface text, or a surface built from it, was refused. The code is
/// carried only when it is one of `GroupSurfaceTextCode`.
public enum GroupSurfaceTextError: Error, Equatable, Sendable {
    case unknownCode
    case emptyText(GroupSurfaceTextCode)
    case textTooLong(GroupSurfaceTextCode)
    case unprintableCharacter(GroupSurfaceTextCode)
    /// A `{` or `}` that is not `{group}`.
    case unknownPlaceholder(GroupSurfaceTextCode)
    /// The display name the surface would show breaks the rules a group
    /// definition holds its display name to.
    case invalidDisplayName
    /// The skeleton did not decode as a skeleton. Never expected: the
    /// skeleton is fixed and every text is escaped.
    case skeletonNotDecodable

    public var reasonCode: String {
        switch self {
        case .unknownCode: return "unknown_surface_text_code"
        case .emptyText: return "empty_surface_text"
        case .textTooLong: return "surface_text_too_long"
        case .unprintableCharacter: return "unprintable_character"
        case .unknownPlaceholder: return "unknown_placeholder"
        case .invalidDisplayName: return "invalid_display_name"
        case .skeletonNotDecodable: return "skeleton_not_decodable"
        }
    }
}

/// Code to text for the owner surface of one group. It holds only what the
/// group words differently; every other code is shown in neutral English.
///
/// On the wire it is one JSON object, code to text. Decoding validates.
public struct GroupSurfaceText: Equatable, Sendable, Codable {
    /// In Unicode scalars (code points).
    public static let maximumTextLength = 400
    /// The text CellBase ships: every code in neutral English.
    public static let neutralEnglish = GroupSurfaceText()

    /// What this group words differently.
    public let texts: [GroupSurfaceTextCode: String]

    public init() {
        self.texts = [:]
    }

    public init(validating texts: [String: String]) throws {
        var checked: [GroupSurfaceTextCode: String] = [:]
        for (key, text) in texts {
            guard let code = GroupSurfaceTextCode(rawValue: key) else {
                throw GroupSurfaceTextError.unknownCode
            }
            try Self.validate(text, for: code)
            checked[code] = text
        }
        self.texts = checked
    }

    /// The pattern for `code`, with `{group}` still in it.
    public func pattern(for code: GroupSurfaceTextCode) -> String {
        texts[code] ?? code.neutralEnglish
    }

    /// The text for `code`, each `{group}` replaced by `displayName` once: the
    /// name is never read as a pattern.
    public func text(_ code: GroupSurfaceTextCode, displayName: String) -> String {
        pattern(for: code).replacingOccurrences(of: "{" + GroupSurfaceTextCode.groupPlaceholder + "}", with: displayName)
    }

    private static func validate(_ text: String, for code: GroupSurfaceTextCode) throws {
        guard text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw GroupSurfaceTextError.emptyText(code)
        }
        guard GroupNameRules.length(text) <= maximumTextLength else {
            throw GroupSurfaceTextError.textTooLong(code)
        }
        guard GroupNameRules.hasUnprintableInDisplayText(text) == false else {
            throw GroupSurfaceTextError.unprintableCharacter(code)
        }
        let withoutPlaceholder = text.replacingOccurrences(of: "{" + GroupSurfaceTextCode.groupPlaceholder + "}", with: "")
        guard withoutPlaceholder.contains("{") == false, withoutPlaceholder.contains("}") == false else {
            throw GroupSurfaceTextError.unknownPlaceholder(code)
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode([String: String].self)
        do {
            try self.init(validating: raw)
        } catch let error as GroupSurfaceTextError {
            throw Swift.DecodingError.dataCorruptedError(in: container, debugDescription: error.reasonCode)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Dictionary(uniqueKeysWithValues: texts.map { ($0.key.rawValue, $0.value) }))
    }
}

/// The two approved owner surfaces of a group.
public enum GroupSurface: String, CaseIterable, Sendable {
    /// Proposals, owners, agreement, roles and journal.
    case owner
    /// Giving one role.
    case newRole = "new-role"

    /// The codes this surface shows, each exactly once.
    public var codes: [GroupSurfaceTextCode] {
        GroupSurfaceTextCode.allCases.filter { $0.surface == self }
    }
}

/// Builds the approved owner surface for any group: the same skeleton for
/// every group, bound with the reference label `group` to that group's own
/// cell and to no other.
public enum GroupSurfaceConfiguration {
    /// The label the skeleton reads the group cell by.
    public static let referenceLabel = GroupEntityContract.label

    /// The skeleton of `surface` as JSON: two-space indentation, keys in the
    /// approved order, one newline at the end. With the text a group gives
    /// for the approved wording, the bytes are the approved file's.
    public static func skeletonData(
        _ surface: GroupSurface,
        displayName: String,
        text: GroupSurfaceText = .neutralEnglish
    ) throws -> Data {
        try checkDisplayName(displayName)
        var out = ""
        var rest = Substring(template(of: surface))
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "}}"),
                  let code = GroupSurfaceTextCode(rawValue: String(rest[open.upperBound..<close.lowerBound])),
                  code.surface == surface else {
                throw GroupSurfaceTextError.skeletonNotDecodable
            }
            out += jsonEscaped(text.text(code, displayName: displayName))
            rest = rest[close.upperBound...]
        }
        out += rest
        out += "\n"
        return Data(out.utf8)
    }

    /// The skeleton of `surface` as a skeleton.
    public static func skeleton(
        _ surface: GroupSurface,
        displayName: String,
        text: GroupSurfaceText = .neutralEnglish
    ) throws -> SkeletonElement {
        let data = try skeletonData(surface, displayName: displayName, text: text)
        do {
            return try JSONDecoder().decode(SkeletonElement.self, from: data)
        } catch {
            throw GroupSurfaceTextError.skeletonNotDecodable
        }
    }

    /// The configuration of `surface` for the group named `names`: its
    /// skeleton, and one reference, to the group cell, with label `group`.
    /// The vault is not referenced; the owners reach it through the group.
    public static func make(
        _ surface: GroupSurface,
        names: GroupNames,
        displayName: String,
        text: GroupSurfaceText = .neutralEnglish
    ) throws -> CellConfiguration {
        let skeleton = try skeleton(surface, displayName: displayName, text: text)
        var configuration = CellConfiguration(
            name: text.text(surface == .owner ? .ownerTitle : .newRoleTitle, displayName: displayName),
            cellReferences: [CellReference(endpoint: names.groupEndpoint, subscribeFeed: true, label: referenceLabel)]
        )
        configuration.skeleton = skeleton
        return configuration
    }

    /// The configuration of `surface` for the group `definition` declares.
    public static func make(
        _ surface: GroupSurface,
        for definition: GroupDefinition,
        text: GroupSurfaceText = .neutralEnglish
    ) throws -> CellConfiguration {
        try make(surface, names: definition.names, displayName: definition.displayName, text: text)
    }

    /// The rules `GroupDefinition` holds its display name to.
    private static func checkDisplayName(_ displayName: String) throws {
        guard displayName == displayName.trimmingCharacters(in: .whitespacesAndNewlines),
              displayName.isEmpty == false,
              GroupNameRules.length(displayName) <= GroupDefinition.maximumDisplayNameLength,
              GroupNameRules.hasUnprintableInDisplayText(displayName) == false else {
            throw GroupSurfaceTextError.invalidDisplayName
        }
    }

    /// The inside of a JSON string, escaped as the approved files are
    /// written: quote, backslash and control characters, nothing else.
    static func jsonEscaped(_ text: String) -> String {
        var out = ""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": out += "\\\""
            case "\\": out += "\\\\"
            case "\u{08}": out += "\\b"
            case "\u{0C}": out += "\\f"
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where scalar.value < 0x20:
                let hex = String(scalar.value, radix: 16)
                out += "\\u" + String(repeating: "0", count: 4 - hex.count) + hex
            default:
                out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    /// The approved skeleton of `surface`, each text a `{{code}}`.
    static func template(of surface: GroupSurface) -> String {
        switch surface {
        case .owner: return ownerTemplate
        case .newRole: return newRoleTemplate
        }
    }

    static let ownerTemplate = #"""
{
  "VStack": {
    "spacing": 14,
    "elements": [
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "Text": {
                "text": "{{owner.title}}",
                "modifiers": {
                  "foregroundColor": "#172033",
                  "fontStyle": "title2",
                  "fontWeight": "700"
                }
              }
            },
            {
              "Text": {
                "text": "{{owner.about}}",
                "modifiers": {
                  "foregroundColor": "#556273",
                  "fontSize": 14
                }
              }
            },
            {
              "Text": {
                "keypath": "group.state.keyNote",
                "modifiers": {
                  "foregroundColor": "#92400E",
                  "fontSize": 13
                }
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      },
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "Text": {
                "text": "{{owner.pending.heading}}",
                "modifiers": {
                  "foregroundColor": "#92400E",
                  "fontStyle": "headline"
                }
              }
            },
            {
              "List": {
                "elements": [],
                "keypath": "group.state.proposals",
                "selectionMode": "none",
                "modifiers": {
                  "itemSpacing": 8
                },
                "flowElementSkeleton": {
                  "VStack": {
                    "spacing": 2,
                    "elements": [
                      {
                        "Text": {
                          "keypath": "title",
                          "modifiers": {
                            "foregroundColor": "#172033",
                            "fontWeight": "700"
                          }
                        }
                      },
                      {
                        "Text": {
                          "keypath": "summary",
                          "modifiers": {
                            "foregroundColor": "#172033",
                            "fontSize": 14
                          }
                        }
                      },
                      {
                        "Text": {
                          "keypath": "rule",
                          "modifiers": {
                            "foregroundColor": "#556273",
                            "fontSize": 13
                          }
                        }
                      },
                      {
                        "HStack": {
                          "spacing": 8,
                          "modifiers": {
                            "wrap": true
                          },
                          "elements": [
                            {
                              "Button": {
                                "keypath": "group.proposal.approve",
                                "label": "{{owner.pending.approve}}",
                                "payload": {}
                              }
                            },
                            {
                              "Button": {
                                "keypath": "group.proposal.reject",
                                "label": "{{owner.pending.reject}}",
                                "payload": {},
                                "modifiers": {
                                  "background": "#FFFFFF",
                                  "borderColor": "#FCA5A5",
                                  "borderWidth": 1,
                                  "cornerRadius": 6,
                                  "foregroundColor": "#B91C1C"
                                }
                              }
                            }
                          ]
                        }
                      }
                    ]
                  }
                }
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#FCD34D",
            "maxWidthInfinity": true,
            "visibility": {
              "when": {
                "equals": true,
                "keypath": "group.state.hasProposals",
                "scope": "root"
              }
            }
          }
        }
      },
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "HStack": {
                "spacing": 8,
                "elements": [
                  {
                    "Text": {
                      "text": "{{owner.owners.heading}}",
                      "modifiers": {
                        "foregroundColor": "#172033",
                        "fontStyle": "headline"
                      }
                    }
                  },
                  {
                    "Spacer": {}
                  },
                  {
                    "Text": {
                      "keypath": "group.state.policyLabel",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  }
                ]
              }
            },
            {
              "List": {
                "elements": [],
                "keypath": "group.state.owners",
                "selectionMode": "none",
                "modifiers": {
                  "itemSpacing": 8
                },
                "flowElementSkeleton": {
                  "VStack": {
                    "spacing": 2,
                    "elements": [
                      {
                        "HStack": {
                          "spacing": 8,
                          "elements": [
                            {
                              "Text": {
                                "keypath": "name",
                                "modifiers": {
                                  "foregroundColor": "#172033",
                                  "fontWeight": "700"
                                }
                              }
                            },
                            {
                              "Spacer": {}
                            },
                            {
                              "Text": {
                                "keypath": "since",
                                "modifiers": {
                                  "foregroundColor": "#0F766E",
                                  "fontSize": 13
                                }
                              }
                            }
                          ]
                        }
                      }
                    ]
                  }
                }
              }
            },
            {
              "Button": {
                "keypath": "group.owner.propose",
                "label": "{{owner.owners.propose}}",
                "payload": {},
                "modifiers": {
                  "background": "#FFFFFF",
                  "borderColor": "#CBD5E1",
                  "borderWidth": 1,
                  "cornerRadius": 6,
                  "foregroundColor": "#334155"
                }
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      },
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "Text": {
                "text": "{{owner.agreement.heading}}",
                "modifiers": {
                  "foregroundColor": "#172033",
                  "fontStyle": "headline"
                }
              }
            },
            {
              "List": {
                "elements": [],
                "keypath": "group.state.agreement",
                "selectionMode": "none",
                "modifiers": {
                  "itemSpacing": 8
                },
                "flowElementSkeleton": {
                  "VStack": {
                    "spacing": 2,
                    "elements": [
                      {
                        "HStack": {
                          "spacing": 8,
                          "elements": [
                            {
                              "Text": {
                                "keypath": "action",
                                "modifiers": {
                                  "foregroundColor": "#172033",
                                  "fontWeight": "700"
                                }
                              }
                            },
                            {
                              "Spacer": {}
                            },
                            {
                              "Text": {
                                "keypath": "requires",
                                "modifiers": {
                                  "foregroundColor": "#172033",
                                  "fontSize": 13
                                }
                              }
                            }
                          ]
                        }
                      }
                    ]
                  }
                }
              }
            },
            {
              "VStack": {
                "spacing": 4,
                "elements": [
                  {
                    "Text": {
                      "text": "{{owner.agreement.switch}}",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  },
                  {
                    "Picker": {
                      "keypath": "group.state.agreementTemplates",
                      "optionLabelKeypath": "label",
                      "selectionStateKeypath": "group.state.selectedTemplate",
                      "selectionValueKeypath": "id",
                      "selectionPayloadMode": "item_id",
                      "placeholder": "{{owner.agreement.choose}}"
                    }
                  }
                ]
              }
            },
            {
              "Button": {
                "keypath": "group.agreement.propose",
                "label": "{{owner.agreement.propose}}",
                "payload": {},
                "modifiers": {
                  "background": "#FFFFFF",
                  "borderColor": "#CBD5E1",
                  "borderWidth": 1,
                  "cornerRadius": 6,
                  "foregroundColor": "#334155"
                }
              }
            },
            {
              "Text": {
                "text": "{{owner.agreement.note}}",
                "modifiers": {
                  "foregroundColor": "#556273",
                  "fontSize": 12
                }
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      },
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "HStack": {
                "spacing": 8,
                "elements": [
                  {
                    "Text": {
                      "text": "{{owner.roles.heading}}",
                      "modifiers": {
                        "foregroundColor": "#172033",
                        "fontStyle": "headline"
                      }
                    }
                  },
                  {
                    "Spacer": {}
                  },
                  {
                    "Text": {
                      "keypath": "group.state.rolesCount",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  }
                ]
              }
            },
            {
              "List": {
                "elements": [],
                "keypath": "group.state.roles",
                "selectionMode": "none",
                "modifiers": {
                  "itemSpacing": 8
                },
                "flowElementSkeleton": {
                  "VStack": {
                    "spacing": 2,
                    "elements": [
                      {
                        "HStack": {
                          "spacing": 8,
                          "elements": [
                            {
                              "Text": {
                                "keypath": "holder",
                                "modifiers": {
                                  "foregroundColor": "#172033",
                                  "fontWeight": "700"
                                }
                              }
                            },
                            {
                              "Spacer": {}
                            },
                            {
                              "Text": {
                                "keypath": "status",
                                "modifiers": {
                                  "foregroundColor": "#0F766E",
                                  "fontSize": 13
                                }
                              }
                            }
                          ]
                        }
                      },
                      {
                        "HStack": {
                          "spacing": 8,
                          "elements": [
                            {
                              "Text": {
                                "keypath": "detail",
                                "modifiers": {
                                  "foregroundColor": "#556273",
                                  "fontSize": 13
                                }
                              }
                            },
                            {
                              "Spacer": {}
                            },
                            {
                              "Button": {
                                "keypath": "group.role.revoke",
                                "label": "{{owner.roles.revoke}}",
                                "payload": {},
                                "modifiers": {
                                  "background": "#FFFFFF",
                                  "borderColor": "#FCA5A5",
                                  "borderWidth": 1,
                                  "cornerRadius": 6,
                                  "foregroundColor": "#B91C1C",
                                  "visibility": {
                                    "when": {
                                      "equals": true,
                                      "keypath": "revocable",
                                      "scope": "item"
                                    }
                                  },
                                  "fontSize": 13
                                }
                              }
                            }
                          ]
                        }
                      }
                    ]
                  }
                }
              }
            },
            {
              "Button": {
                "keypath": "group.role.new",
                "label": "{{owner.roles.new}}",
                "payload": {}
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      },
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "Text": {
                "text": "{{owner.journal.heading}}",
                "modifiers": {
                  "foregroundColor": "#172033",
                  "fontStyle": "headline"
                }
              }
            },
            {
              "List": {
                "elements": [],
                "keypath": "group.state.journal",
                "selectionMode": "none",
                "modifiers": {
                  "itemSpacing": 8
                },
                "flowElementSkeleton": {
                  "VStack": {
                    "spacing": 2,
                    "elements": [
                      {
                        "HStack": {
                          "spacing": 8,
                          "elements": [
                            {
                              "Text": {
                                "keypath": "when",
                                "modifiers": {
                                  "foregroundColor": "#556273",
                                  "fontSize": 13
                                }
                              }
                            },
                            {
                              "Text": {
                                "keypath": "what",
                                "modifiers": {
                                  "foregroundColor": "#172033",
                                  "fontSize": 13
                                }
                              }
                            }
                          ]
                        }
                      }
                    ]
                  }
                }
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      }
    ]
  }
}
"""#

    static let newRoleTemplate = #"""
{
  "VStack": {
    "spacing": 14,
    "elements": [
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "Text": {
                "text": "{{new-role.title}}",
                "modifiers": {
                  "foregroundColor": "#172033",
                  "fontStyle": "title2",
                  "fontWeight": "700"
                }
              }
            },
            {
              "VStack": {
                "spacing": 4,
                "elements": [
                  {
                    "Text": {
                      "text": "{{new-role.recipient}}",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  },
                  {
                    "TextField": {
                      "sourceKeypath": "group.state.newRole.recipient",
                      "targetKeypath": "group.newRole.recipient.set",
                      "placeholder": "{{new-role.recipient.placeholder}}"
                    }
                  }
                ]
              }
            },
            {
              "Text": {
                "keypath": "group.state.newRole.recipientResolved",
                "modifiers": {
                  "foregroundColor": "#0F766E",
                  "fontSize": 13
                }
              }
            },
            {
              "VStack": {
                "spacing": 4,
                "elements": [
                  {
                    "Text": {
                      "text": "{{new-role.role}}",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  },
                  {
                    "Picker": {
                      "keypath": "group.state.newRole.roles",
                      "optionLabelKeypath": "label",
                      "selectionStateKeypath": "group.state.newRole.selectedRole",
                      "selectionValueKeypath": "id",
                      "selectionPayloadMode": "item_id",
                      "placeholder": "{{new-role.role.placeholder}}"
                    }
                  }
                ]
              }
            },
            {
              "VStack": {
                "spacing": 4,
                "elements": [
                  {
                    "Text": {
                      "text": "{{new-role.cohort}}",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  },
                  {
                    "Picker": {
                      "keypath": "group.state.newRole.cohorts",
                      "optionLabelKeypath": "label",
                      "selectionStateKeypath": "group.state.newRole.selectedCohort",
                      "selectionValueKeypath": "id",
                      "selectionPayloadMode": "item_id",
                      "placeholder": "{{new-role.cohort.placeholder}}"
                    }
                  }
                ]
              }
            },
            {
              "VStack": {
                "spacing": 4,
                "elements": [
                  {
                    "Text": {
                      "text": "{{new-role.valid-until}}",
                      "modifiers": {
                        "foregroundColor": "#556273",
                        "fontSize": 13
                      }
                    }
                  },
                  {
                    "TextField": {
                      "sourceKeypath": "group.state.newRole.validUntil",
                      "targetKeypath": "group.newRole.validUntil.set",
                      "placeholder": "{{new-role.valid-until.placeholder}}"
                    }
                  }
                ]
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      },
      {
        "VStack": {
          "spacing": 10,
          "elements": [
            {
              "Text": {
                "text": "{{new-role.preview.heading}}",
                "modifiers": {
                  "foregroundColor": "#172033",
                  "fontStyle": "headline"
                }
              }
            },
            {
              "Text": {
                "keypath": "group.state.newRole.preview",
                "modifiers": {
                  "foregroundColor": "#172033",
                  "fontSize": 14
                }
              }
            },
            {
              "Text": {
                "keypath": "group.state.newRole.rule",
                "modifiers": {
                  "foregroundColor": "#556273",
                  "fontSize": 13
                }
              }
            },
            {
              "HStack": {
                "spacing": 8,
                "modifiers": {
                  "wrap": true
                },
                "elements": [
                  {
                    "Button": {
                      "keypath": "group.newRole.submit",
                      "label": "{{new-role.submit}}",
                      "payload": {}
                    }
                  },
                  {
                    "Button": {
                      "keypath": "group.newRole.cancel",
                      "label": "{{new-role.cancel}}",
                      "payload": {},
                      "modifiers": {
                        "background": "#FFFFFF",
                        "borderColor": "#CBD5E1",
                        "borderWidth": 1,
                        "cornerRadius": 6,
                        "foregroundColor": "#334155"
                      }
                    }
                  }
                ]
              }
            }
          ],
          "modifiers": {
            "padding": 16,
            "background": "#FFFFFF",
            "cornerRadius": 12,
            "borderWidth": 1,
            "borderColor": "#E2E8F0",
            "maxWidthInfinity": true
          }
        }
      }
    ]
  }
}
"""#
}
