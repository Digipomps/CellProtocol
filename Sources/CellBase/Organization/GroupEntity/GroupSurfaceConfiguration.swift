// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// The owner surface of a group: the approved skeletons, the same for every
// group. What differs between two groups is the cell the surface references
// and the words it shows. Both come from the one group definition: the cell
// is the group's own, by its `GroupNames`, and the words are the codes of its
// `messages` table that have a `surface`. No group's name and no other
// sentence is in this file.

/// Why a surface was not built.
public enum GroupSurfaceError: Error, Equatable, Sendable {
    /// The display name the surface would show breaks the rules a group
    /// definition holds its display name to. Never expected from a
    /// definition, which is held to them already.
    case invalidDisplayName
    /// The skeleton did not decode as a skeleton. Never expected: the
    /// skeleton is fixed and every text is escaped.
    case skeletonNotDecodable

    public var reasonCode: String {
        switch self {
        case .invalidDisplayName: return "invalid_display_name"
        case .skeletonNotDecodable: return "skeleton_not_decodable"
        }
    }
}

/// The two approved owner surfaces of a group.
public enum GroupSurface: String, CaseIterable, Sendable {
    /// Proposals, owners, agreement, roles and journal.
    case owner
    /// Giving one role.
    case newRole = "new-role"

    /// The codes this surface shows, each exactly once.
    public var codes: [GroupMessageCode] {
        GroupMessageCode.allCases.filter { $0.surface == self }
    }

    /// The code of the surface's title, which also names its configuration.
    public var titleCode: GroupMessageCode {
        switch self {
        case .owner: return .ownerTitle
        case .newRole: return .newRoleTitle
        }
    }
}

/// Builds the approved owner surface for any group: the same skeleton for
/// every group, bound with the reference label `group` to that group's own
/// cell and to no other, in the words that group's definition declares.
///
/// There is one way in, the definition: the cell a surface signs through, the
/// name it shows and the words around it cannot come from two groups.
public enum GroupSurfaceConfiguration {
    /// The label the skeleton reads the group cell by.
    public static let referenceLabel = GroupEntityContract.label

    /// The skeleton of `surface` for the group `definition` declares, as
    /// JSON: two-space indentation, keys in the approved order, one newline
    /// at the end. With the approved wording in the definition, the bytes are
    /// the approved file's.
    public static func skeletonData(_ surface: GroupSurface, for definition: GroupDefinition) throws -> Data {
        try skeletonData(surface, displayName: definition.displayName, messages: definition.messages)
    }

    /// The skeleton of `surface` for the group `definition` declares.
    public static func skeleton(_ surface: GroupSurface, for definition: GroupDefinition) throws -> SkeletonElement {
        try skeleton(surface, displayName: definition.displayName, messages: definition.messages)
    }

    /// The configuration of `surface` for the group `definition` declares:
    /// its skeleton, and one reference, to the group cell, with label
    /// `group`. The vault is not referenced; the owners reach it through the
    /// group.
    public static func make(_ surface: GroupSurface, for definition: GroupDefinition) throws -> CellConfiguration {
        try make(surface, names: definition.names, displayName: definition.displayName, messages: definition.messages)
    }

    /// The reference the holder's surface «Mine roller» (approved skeleton
    /// `min-rolle.v2.json`) reads its data by: label `myRole`, to the
    /// group's membership cell, whose `state` answers the requester's own
    /// roles under an Agreement with that cell (a holder of a credential
    /// the group issued to the requester's key). The skeleton reads
    /// `myRole.state.roles`, `myRole.state.hasRevoked` and
    /// `myRole.state.revokedNote`. The cell has no flow, so the reference
    /// does not subscribe.
    public static func myRoleReference(for definition: GroupDefinition) -> CellReference {
        CellReference(
            endpoint: definition.names.membershipEndpoint,
            subscribeFeed: false,
            label: GroupMembershipContract.holderLabel
        )
    }

    static func skeletonData(_ surface: GroupSurface, displayName: String, messages: GroupMessageTable) throws -> Data {
        try checkDisplayName(displayName)
        var out = ""
        var rest = Substring(template(of: surface))
        while let open = rest.range(of: "{{") {
            out += rest[..<open.lowerBound]
            guard let close = rest[open.upperBound...].range(of: "}}"),
                  let code = GroupMessageCode(rawValue: String(rest[open.upperBound..<close.lowerBound])),
                  code.surface == surface else {
                throw GroupSurfaceError.skeletonNotDecodable
            }
            out += jsonEscaped(text(code, displayName: displayName, messages: messages))
            rest = rest[close.upperBound...]
        }
        out += rest
        out += "\n"
        return Data(out.utf8)
    }

    static func skeleton(_ surface: GroupSurface, displayName: String, messages: GroupMessageTable) throws -> SkeletonElement {
        let data = try skeletonData(surface, displayName: displayName, messages: messages)
        do {
            return try JSONDecoder().decode(SkeletonElement.self, from: data)
        } catch {
            throw GroupSurfaceError.skeletonNotDecodable
        }
    }

    static func make(
        _ surface: GroupSurface,
        names: GroupNames,
        displayName: String,
        messages: GroupMessageTable
    ) throws -> CellConfiguration {
        let skeleton = try skeleton(surface, displayName: displayName, messages: messages)
        var configuration = CellConfiguration(
            name: text(surface.titleCode, displayName: displayName, messages: messages),
            cellReferences: [CellReference(endpoint: names.groupEndpoint, subscribeFeed: true, label: referenceLabel)]
        )
        configuration.skeleton = skeleton
        return configuration
    }

    /// The words for `code`, `{group}` replaced by the display name once:
    /// the name is never read as a pattern.
    static func text(_ code: GroupMessageCode, displayName: String, messages: GroupMessageTable) -> String {
        messages.sentence(code, ["group": displayName])
    }

    /// The rules `GroupDefinition` holds its display name to.
    private static func checkDisplayName(_ displayName: String) throws {
        guard displayName == displayName.trimmingCharacters(in: .whitespacesAndNewlines),
              displayName.isEmpty == false,
              GroupNameRules.length(displayName) <= GroupDefinition.maximumDisplayNameLength,
              GroupNameRules.hasUnprintableInDisplayText(displayName) == false else {
            throw GroupSurfaceError.invalidDisplayName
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

    /// The approved skeleton of `surface`, each text a `{{code}}` of
    /// `GroupMessageCode`.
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
        "List": {
          "elements": [],
          "keypath": "group.state.proposals",
          "selectionMode": "none",
          "modifiers": {
            "itemSpacing": 14
          },
          "flowElementSkeleton": {
            "VStack": {
              "spacing": 10,
              "elements": [
                {
                  "Text": {
                    "text": "{{owner.pending.heading}}",
                    "modifiers": {
                      "foregroundColor": "#92400E",
                      "fontStyle": "headline",
                      "visibility": {
                        "when": {
                          "equals": true,
                          "keypath": "first",
                          "scope": "item"
                        }
                      }
                    }
                  }
                },
                {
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
              ],
              "modifiers": {
                "padding": 16,
                "background": "#FFFFFF",
                "cornerRadius": 12,
                "borderWidth": 1,
                "borderColor": "#FCD34D",
                "maxWidthInfinity": true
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
                      "selectionActionKeypath": "group.agreement.template.set",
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
                                  "fontSize": 13,
                                  "width": 84,
                                  "lineLimit": 1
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
                      "selectionActionKeypath": "group.newRole.role.set",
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
                      "selectionActionKeypath": "group.newRole.cohort.set",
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
