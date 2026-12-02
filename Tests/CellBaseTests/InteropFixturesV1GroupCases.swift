// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  InteropFixturesV1GroupCases.swift
//
//  Golden cases for the pure types of the group entity: a group's definition
//  and the two hashes derived from it, its names, the role catalogue on the
//  wire, the challenge an approval's passkey answers, the hash of an event in
//  the group's own log, display-name folding and the keys and codes the two
//  cells share with their callers. Python and Go must reach the same bytes
//  and the same verdicts. None of these cases is signed.
//
//  `canonicalBase64` and `canonicalSHA256Hex` by type:
//    GroupDefinition              the canonical file bytes
//    GroupDefinitionRefused       the input, unchanged; the verdict is the reason code
//    GroupDefinitionHashInput     tag + canonical hashed fields; the SHA-256 is the definition hash
//    GroupDefinitionSeal          the unsigned seal's canonical bytes; the SHA-256 is the expected seal hash
//    GroupNames, GroupNamesRefused, GroupRoleCatalogue
//                                 the value as sorted-key JSON (refused: the input)
//    GroupApprovalChallengeInput  the bytes that are hashed; the SHA-256 is the challenge
//    GroupProposalEvent           tag + canonical event; the SHA-256 is the event hash
//    GroupDisplayName             the folded name as UTF-8
//    GroupContract                the contract as sorted-key JSON
//  The ledger types are in InteropFixturesV1GroupLedgerCases.swift.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import CellBase

extension InteropFixturesV1Tests {
    /// The identity that owns a group's two cells. A public test key.
    static let groupCellOwner = party("group-cell-owner", uuid: "0D9A0000-0000-4000-8000-0000000C0E11")

    static let groupAnchorID = "entity:interop-group"
    static let groupSealedAt = "2026-10-01T00:00:00Z"

    static func groupDraft() throws -> GroupDefinition.Draft {
        GroupDefinition.Draft(
            anchor: try GroupAnchor(validating: groupAnchorID),
            names: try GroupNames(validatingGroup: "InteropGroup", vault: "InteropVault"),
            displayName: "Interop Group (test)",
            credentialType: "InteropRoleCredential",
            ownershipTemplateID: OwnershipAgreement.rolesOneGovernanceAll.templateID,
            sealedAt: groupSealedAt,
            timeZoneID: "Europe/Oslo",
            initialRoles: .closed([
                GroupRole(id: "student", label: "Student"),
                GroupRole(id: "researcher", label: "Forsker (researcher)"),
            ]),
            purposePrefix: "purpose://test.interop-group.",
            founders: [alice.descriptor, bob.descriptor],
            custodianKey: custodian.descriptor,
            cellOwnerKey: groupCellOwner.descriptor,
            keyCustody: .softwareTestKeyAllowed,
            messages: try GroupMessageTable(validating: [
                "requires.all": "alle eiere",
                "proposal.rule": "Regel «{rule}» krever {requires}. {approved} har godkjent.",
            ]),
            trust: .pinned(genesisOpenUntil: "2026-10-08T00:00:00Z")
        )
    }

    static func groupCase(
        _ id: String, type: String, description: String,
        encoded: Data, canonical: Data, verdict: String, related: [String: String] = [:]
    ) -> Case {
        Case(
            id: id, flow: "group", type: type, description: description,
            excludedTopLevelKeys: [], encoded: encoded, canonical: canonical,
            signer: nil, signature: nil, signatureValid: false, verdict: verdict, related: related)
    }

    static func groupJSON(_ object: Any) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static func groupDefinitionVerdict(_ data: Data) -> String {
        do {
            _ = try GroupDefinition.decode(data)
            return "valid"
        } catch let error as GroupDefinitionError {
            return error.reasonCode
        } catch {
            return "error"
        }
    }

    static func groupNamesVerdict(_ data: Data) -> String {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: String],
              let group = object["group"], let vault = object["vault"] else {
            return "undecodable"
        }
        do {
            _ = try GroupNames(validatingGroup: group, vault: vault)
            return "valid"
        } catch let error as GroupNameError {
            return error.reasonCode
        } catch {
            return "error"
        }
    }

    /// The keys, grants and codes of the two cells. Nothing here names a group.
    static func groupContractObject() -> [String: Any] {
        [
            "group": [
                "label": GroupEntityContract.label,
                "open": GroupEntityContract.openKeys,
                "read": GroupEntityContract.readKeys,
                "write": GroupEntityContract.writeKeys,
                "readPermission": "r---",
                "writePermission": "-w--",
                "purposeNames": GroupEntityContract.purposeNames,
                "unknownPurpose": GroupEntityContract.unknownPurpose,
            ] as [String: Any],
            "vault": [
                "label": OrganizationVaultCellContract.label,
                "ownerOnlyReads": OrganizationVaultCellContract.ownerOnlyReads.sorted(),
                "ownerOnlyMutations": OrganizationVaultCellContract.ownerOnlyMutations.sorted(),
                "operatorAdmission": OrganizationVaultCellContract.operatorAdmission,
                "operator": OrganizationVaultCellContract.operatorKeys,
            ] as [String: Any],
            "refusalCodes": GroupEntityRefusal.allCases.map(\.rawValue),
            "nonceRefusalCodes": GroupApprovalNonceRefusal.allCases.map(\.rawValue),
            "approval": [
                "domainSeparator": GroupApprovalChallenge.domainSeparator,
                "maximumAgeSeconds": Int(GroupApprovalChallenge.maximumAge),
                "nonceLength": GroupApprovalChallenge.nonceLength,
                "maximumOutstanding": GroupApprovalNonceBook.maximumOutstanding,
                "maximumOutstandingPerApprover": GroupApprovalNonceBook.maximumOutstandingPerApprover,
            ] as [String: Any],
            "messageCodes": Dictionary(uniqueKeysWithValues: GroupMessageCode.allCases.map { code -> (String, [String: Any]) in
                var entry: [String: Any] = [
                    "placeholders": code.placeholders.sorted(),
                    "requiredPlaceholders": code.requiredPlaceholders.sorted(),
                    "kind": code.isDatePattern ? "date-pattern" : (code.isSeparator ? "separator" : "sentence"),
                    "neutralEnglish": code.neutralEnglish,
                ]
                if let surface = code.surface {
                    entry["surface"] = surface.rawValue
                }
                if code == .newRoleValidUntilPlaceholder {
                    // Not worded by the group: its own date pattern, lower case.
                    entry["unwordedIsLowercased"] = GroupMessageCode.dateFormat.rawValue
                }
                return (code.rawValue, entry)
            }),
            "textRules": [
                "lengthUnit": "unicode-scalar",
                "maximumUnicodeAge": "\(GroupNameRules.maximumUnicodeAge.major).\(GroupNameRules.maximumUnicodeAge.minor)",
                "refusedGeneralCategories": ["Cc", "Cf", "Zl", "Zp", "Cs", "Co", "Cn"],
                "invisibleRangesHex": GroupNameRules.invisibleRanges.map {
                    [String($0.lowerBound, radix: 16), String($0.upperBound, radix: 16)]
                },
                "joinersHex": GroupNameRules.joiners.sorted().map { String($0, radix: 16) },
                "tableSHA256Hex": GroupTextRulesDigest.computed,
                "limits": [
                    "displayName": GroupDefinition.maximumDisplayNameLength,
                    "credentialType": GroupDefinition.maximumCredentialTypeLength,
                    "purposePrefix": GroupDefinition.maximumPurposePrefixLength,
                    "keyUUID": GroupDefinition.maximumKeyUUIDLength,
                    "timeZoneID": GroupDefinition.maximumTimeZoneIDLength,
                    "founders": GroupDefinition.maximumFounders,
                    "roles": GroupRoleCatalogue.maximumRoles,
                    "roleID": GroupRoleCatalogue.maximumIDLength,
                    "roleLabel": GroupRoleCatalogue.maximumLabelLength,
                    "sentence": GroupMessageTable.maximumSentenceLength,
                    "separator": GroupMessageTable.maximumSeparatorLength,
                    "keyNoteLetters": GroupMessageTable.minimumKeyNoteLetters,
                ] as [String: Any],
            ] as [String: Any],
            "proposalEventKinds": GroupProposalEventKind.all.sorted(),
            "ledger": groupLedgerContractObject(),
        ]
    }

    static func groupChallengeInput(_ data: Data) throws -> (Data, OrganizationApprovalDecision, String, Data) {
        struct Input: Codable {
            var proposalHash: Data
            var decision: OrganizationApprovalDecision
            var approverUUID: String
            var nonce: Data
        }
        let input = try JSONDecoder().decode(Input.self, from: data)
        return (input.proposalHash, input.decision, input.approverUUID, input.nonce)
    }

    static func groupCases() throws -> [Case] {
        var cases: [Case] = []
        let definition = try GroupDefinition(validating: try groupDraft())
        let file = try definition.canonicalFileData()
        let fileObject = try groupObject(file)

        // The definition, and what is derived from it.
        cases.append(groupCase("group.definition-validate.valid", type: "GroupDefinition",
            description: "A whole group as data: anchor, cell names, founders (Alice and Bob), the custodian key, the cell owner key, a closed role catalogue and two sentences of its own.",
            encoded: file, canonical: file, verdict: groupDefinitionVerdict(file),
            related: [
                "definitionHashBase64": try definition.definitionHash().base64EncodedString(),
                "expectedSealHashBase64": try definition.expectedSealHash().base64EncodedString(),
                "ownerContext": definition.anchor.ownerContext,
                "custodianContext": definition.anchor.custodianContext,
                "groupEndpoint": definition.names.groupEndpoint,
                "vaultEndpoint": definition.names.vaultEndpoint,
                "foldedDisplayName": definition.foldedDisplayName,
            ]))

        var minimal = fileObject
        minimal["names"] = nil
        minimal["messages"] = nil
        minimal["genesisOpenUntil"] = nil
        minimal["initialRoles"] = ["mode": "open"]
        let minimalData = try groupJSON(minimal)
        let minimalDefinition = try GroupDefinition.decode(minimalData)
        cases.append(groupCase("group.definition-validate.derived-names", type: "GroupDefinition",
            description: "The same group without names, sentences or a genesis window, and with an open catalogue. The canonical bytes carry the derived names and an empty sentence table; the definition hash differs from the valid case only because the names do.",
            encoded: minimalData, canonical: try minimalDefinition.canonicalFileData(),
            verdict: groupDefinitionVerdict(minimalData),
            related: [
                "definitionHashBase64": try minimalDefinition.definitionHash().base64EncodedString(),
                "expectedSealHashBase64": try minimalDefinition.expectedSealHash().base64EncodedString(),
                "groupEndpoint": minimalDefinition.names.groupEndpoint,
                "vaultEndpoint": minimalDefinition.names.vaultEndpoint,
            ]))

        let refused: [(String, String, (inout [String: Any]) -> Void)] = [
            ("unknown-key", "A key the format does not have: the node owner is never named by a file.",
             { $0["operatorKey"] = $0["cellOwnerKey"] }),
            ("custody-missing", "keyCustody left out is not read as either value.",
             { $0["keyCustody"] = nil }),
            ("invalid-anchor", "An upper-case letter in the slug.",
             { $0["anchorID"] = "entity:Interop-Group" }),
            ("names-collide", "The two cell names differ only in case.",
             { $0["names"] = ["group": "InteropGroup", "vault": "interopgroup"] }),
            ("custodian-is-cell-owner", "The group key is also the cell owner.",
             { $0["cellOwnerKey"] = $0["custodianKey"] }),
            ("founder-is-group-identity", "The custodian is listed as a founder.",
             { $0["founders"] = [$0["custodianKey"] as Any] }),
            ("duplicate-founder", "Alice twice.",
             { $0["founders"] = [($0["founders"] as! [Any])[0], ($0["founders"] as! [Any])[0]] }),
            ("template-unmet", "all-two with one founder can never be met.",
             { $0["founders"] = [($0["founders"] as! [Any])[0]]; $0["ownershipTemplateID"] = "all-two" }),
            ("unknown-message-code", "A sentence for a code no cell says.",
             { $0["messages"] = ["journal.deleted": "x"] }),
            ("unknown-placeholder", "A sentence that uses a placeholder its code does not have.",
             { $0["messages"] = ["owner.since": "since {when}"] }),
            ("catalogue-duplicate-role", "One role id twice in a closed catalogue.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": "a", "label": "A"], ["id": "a", "label": "B"]]] as [String: Any] }),
            ("display-name-too-long", "One letter with 120 combining marks: one character to a reader, 121 code points. Lengths are counted in code points.",
             { $0["displayName"] = "x" + String(repeating: "\u{0301}", count: 120) }),
            ("display-name-invisible", "A Hangul filler (U+3164) after the name: it shows nothing, and is neither white space nor a format character.",
             { $0["displayName"] = "Interop Group\u{3164}" }),
            ("display-name-too-new", "A character assigned in Unicode 16.0 (U+1FADC). Refused by a runtime that knows it and by one that does not.",
             { $0["displayName"] = "Interop Group \u{1FADC}" }),
            ("display-name-joiner-first", "A zero width joiner that joins nothing.",
             { $0["displayName"] = "\u{200D}Interop Group" }),
            ("role-id-joiner", "A role id is an identifier: no joiner in it.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": "stu\u{200C}dent", "label": "Student"]]] as [String: Any] }),
            ("null-genesis-window", "JSON null is not read as a key left out.",
             { $0["genesisOpenUntil"] = NSNull() }),
            ("null-roles", "An open catalogue with roles set to null.",
             { $0["initialRoles"] = ["mode": "open", "roles": NSNull()] as [String: Any] }),
            ("time-zone-abbreviation", "A time zone is UTC or an IANA name with an area and a location. An abbreviation is refused whether or not the runtime knows it.",
             { $0["timeZoneID"] = "PST" }),
            ("time-zone-unknown", "A well-formed name the time zone database does not have.",
             { $0["timeZoneID"] = "Europe/Atlantis" }),
            ("missing-placeholder", "A preview that names neither who gets the role nor which role.",
             { $0["messages"] = ["new-role.preview": "Confirm routine renewal."] }),
            ("key-note-too-short", "The software-key note worded as a full stop.",
             { $0["messages"] = ["key.note.software": "."] }),
        ]
        for (name, text, change) in refused {
            var object = fileObject
            change(&object)
            let data = try groupJSON(object)
            cases.append(groupCase("group.definition-validate.\(name)", type: "GroupDefinitionRefused",
                description: text, encoded: data, canonical: data, verdict: groupDefinitionVerdict(data)))
        }

        // The longest display name, and one written with joiners.
        for (name, text, displayName) in [
            ("display-name-longest", "One letter with 119 combining marks: 120 code points, the limit.",
             "x" + String(repeating: "\u{0301}", count: 119)),
            ("display-name-joiners", "A name with a zero width non-joiner inside a word and an emoji with its variation selector. Both are kept in the name and left out of the folded name.",
             "\u{0645}\u{06CC}\u{200C}\u{062F}\u{0647}\u{062F} \u{2764}\u{FE0F}"),
        ] {
            var object = fileObject
            object["displayName"] = displayName
            let data = try groupJSON(object)
            let named = try GroupDefinition.decode(data)
            cases.append(groupCase("group.definition-validate.\(name)", type: "GroupDefinition",
                description: text, encoded: data, canonical: try named.canonicalFileData(),
                verdict: groupDefinitionVerdict(data),
                related: ["foldedDisplayName": named.foldedDisplayName]))
        }

        cases.append(groupCase("group.definition-hash", type: "GroupDefinitionHashInput",
            description: "What makes this the same group on every start: tag \"haven.group.definition.v1\\n\" and the canonical fields, without initialRoles, messages and the genesis window. canonicalSHA256Hex is the definition hash.",
            encoded: file, canonical: try definition.definitionHashInput(), verdict: "valid",
            related: ["definitionHashBase64": try definition.definitionHash().base64EncodedString()]))
        cases.append(groupCase("group.seal-hash", type: "GroupDefinitionSeal",
            description: "The genesis seal the definition gives, before any founder has signed. canonicalSHA256Hex is the seal hash a stored vault must match.",
            encoded: file, canonical: try definition.unsignedSeal().canonicalPayloadData(), verdict: "valid",
            related: [
                "expectedSealHashBase64": try definition.expectedSealHash().base64EncodedString(),
                "initialPolicyHashBase64": try definition.initialPolicy().policyHash().base64EncodedString(),
            ]))

        // Names.
        let derived = GroupNames(derivedFrom: definition.anchor)
        for (name, text, group, vault) in [
            ("derived", "The names derived from the anchor entity:interop-group.", derived.group, derived.vault),
            ("chosen", "Names a definition chose for itself.", "InteropGroup", "Interop_Vault-2"),
        ] {
            let data = try groupJSON(["group": group, "vault": vault])
            cases.append(groupCase("group.names.\(name)", type: "GroupNames", description: text,
                encoded: data, canonical: data, verdict: groupNamesVerdict(data),
                related: ["anchorID": definition.anchor.id,
                          "groupEndpoint": GroupNames.endpoint(forCellNamed: group),
                          "vaultEndpoint": GroupNames.endpoint(forCellNamed: vault)]))
        }
        for (name, text, group, vault) in [
            ("collide", "The same name in another case.", "InteropGroup", "INTEROPGROUP"),
            ("reserved", "The node's directory cell keeps its name.", "groups", "InteropVault"),
            ("invalid", "A path separator in a cell name.", "Interop/Group", "InteropVault"),
            ("digit-first", "A name starts with a letter.", "1InteropGroup", "InteropVault"),
        ] {
            let data = try groupJSON(["group": group, "vault": vault])
            cases.append(groupCase("group.names.\(name)", type: "GroupNamesRefused", description: text,
                encoded: data, canonical: data, verdict: groupNamesVerdict(data)))
        }

        // Role catalogue on the wire.
        for (name, text, catalogue) in [
            ("closed", "A closed catalogue lists its roles in order.", definition.initialRoles),
            ("open", "An open catalogue lists none.", GroupRoleCatalogue.open),
        ] {
            let data = try CanonicalPayloadEncoder.data(for: catalogue)
            cases.append(groupCase("group.catalogue-wire.\(name)", type: "GroupRoleCatalogue", description: text,
                encoded: data, canonical: data, verdict: "valid",
                related: ["allowsStudent": String(catalogue.allows("student")), "allowsModerator": String(catalogue.allows("moderator"))]))
        }

        // The approval challenge.
        let proposalHash = bytes("group-proposal-hash")
        let nonce = bytes("group-approval-nonce")
        for decision in [OrganizationApprovalDecision.approve, .reject] {
            let data = try groupJSON([
                "proposalHash": proposalHash.base64EncodedString(),
                "decision": decision.rawValue,
                "approverUUID": alice.uuid,
                "nonce": nonce.base64EncodedString(),
            ])
            let challenge = GroupApprovalChallenge.challenge(
                proposalHash: proposalHash, decision: decision, approverUUID: alice.uuid, nonce: nonce)
            cases.append(groupCase("group.approval-challenge.\(decision.rawValue)", type: "GroupApprovalChallengeInput",
                description: "What Alice's passkey answers to \(decision.rawValue) one proposal: the domain separator, then proposal hash, decision, approver uuid and nonce, each as a four-byte big-endian length and its bytes. canonicalSHA256Hex is the challenge.",
                encoded: data,
                canonical: GroupApprovalChallenge.message(
                    proposalHash: proposalHash, decision: decision, approverUUID: alice.uuid, nonce: nonce),
                verdict: "valid",
                related: ["challengeBase64": challenge.base64EncodedString()]))
        }

        // An event in the group's own log.
        let first = GroupProposalEvent(
            sequence: 1, previousEventHash: nil, at: orgCreatedAt, kind: GroupProposalEventKind.created,
            proposalID: "prop-interop-group", actorUUID: alice.uuid, detail: OrganizationActionClass.roleIssue)
        let second = GroupProposalEvent(
            sequence: 2, previousEventHash: try first.eventHash(), at: orgApprovedAt,
            kind: GroupProposalEventKind.approved, proposalID: "prop-interop-group", actorUUID: bob.uuid, detail: stressText)
        for (name, text, event) in [
            ("first", "The first event of a log has no previous hash.", first),
            ("chained", "The second event carries the hash of the first, and a detail with characters that break naive encoders.", second),
        ] {
            var message = Data(GroupProposalEvent.hashDomainSeparator.utf8)
            message.append(try CanonicalPayloadEncoder.data(for: event))
            cases.append(groupCase("group.proposal-event-hash.\(name)", type: "GroupProposalEvent", description: text,
                encoded: try jsonEncoder().encode(event), canonical: message, verdict: "valid",
                related: ["eventHashBase64": try event.eventHash().base64EncodedString()]))
        }

        // Display-name folding.
        for (name, text, input) in [
            ("plain", "Case is folded.", "Interop Group (TEST)"),
            ("full-width", "Full-width letters become plain ones (NFKC).", "Ｉｎｔｅｒｏｐ Ｇｒｏｕｐ"),
            ("white-space", "Every run of white space, of any kind, becomes one space; the ends are trimmed.", "  Interop\u{00A0}\u{3000}Group\t(test) \n"),
            ("composed", "A letter and a combining mark become one letter; a ligature becomes its letters.", "A\u{030A}pen ﬁre"),
            ("final-sigma", "A word-final sigma is written as sigma.", "ΟΔΟΣ οδος"),
            ("compatibility-capitals", "A compatibility form that holds capitals (TEL, MHz) is taken apart first and lower-cased after.", "\u{2121} \u{3392}"),
            ("sharp-s", "Lower case, upper case, lower case: sharp s, capital sharp s and SS are the same.", "Straße STRASSE \u{1E9E}"),
            ("dotless-i", "Dotless i becomes i on the way through upper case; a dotted capital I keeps its dot.", "\u{0131} I \u{0130}"),
            ("joiners", "The zero width non-joiner, the zero width joiner and the emoji variation selector are left out.", "Sty\u{200C}ret a\u{200D}b \u{2764}\u{FE0F}"),
        ] {
            let data = try groupJSON(["displayName": input])
            cases.append(groupCase("group.name-folding.\(name)", type: "GroupDisplayName", description: text,
                encoded: data, canonical: Data(GroupNameFolding.fold(input).utf8), verdict: "valid"))
        }

        // The node ledger.
        cases.append(contentsOf: try groupLedgerCases(definition: definition))

        // The contract.
        let contract = try groupJSON(groupContractObject())
        cases.append(groupCase("group.contract", type: "GroupContract",
            description: "Keys, grants, refusal codes, sentence codes and their placeholders for the group cell and the vault cell. Cell names are not part of it: they come from each group's definition.",
            encoded: contract, canonical: contract, verdict: "valid"))

        return cases
    }

    private static func groupObject(_ data: Data) throws -> [String: Any] {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw NSError(domain: "InteropFixturesV1", code: 2, userInfo: [NSLocalizedDescriptionKey: "not an object"])
        }
        return object
    }

    /// Recomputes a group case's canonical bytes from its wire bytes with the
    /// Swift types, on this platform.
    static func groupCanonical(type: String, encoded: Data) throws -> Data {
        if let ledger = try groupLedgerCanonical(type: type, encoded: encoded) {
            return ledger
        }
        switch type {
        case "GroupDefinition":
            return try GroupDefinition.decode(encoded).canonicalFileData()
        case "GroupDefinitionRefused":
            guard groupDefinitionVerdict(encoded) != "valid" else {
                throw NSError(domain: "InteropFixturesV1", code: 3, userInfo: [NSLocalizedDescriptionKey: "a refused definition decodes"])
            }
            return encoded
        case "GroupDefinitionHashInput":
            return try GroupDefinition.decode(encoded).definitionHashInput()
        case "GroupDefinitionSeal":
            return try GroupDefinition.decode(encoded).unsignedSeal().canonicalPayloadData()
        case "GroupNames":
            return try CanonicalPayloadEncoder.data(for: try JSONDecoder().decode(GroupNames.self, from: encoded))
        case "GroupNamesRefused":
            guard groupNamesVerdict(encoded) != "valid",
                  (try? JSONDecoder().decode(GroupNames.self, from: encoded)) == nil else {
                throw NSError(domain: "InteropFixturesV1", code: 3, userInfo: [NSLocalizedDescriptionKey: "refused names decode"])
            }
            return encoded
        case "GroupRoleCatalogue":
            return try CanonicalPayloadEncoder.data(for: try JSONDecoder().decode(GroupRoleCatalogue.self, from: encoded))
        case "GroupApprovalChallengeInput":
            let (proposalHash, decision, approverUUID, nonce) = try groupChallengeInput(encoded)
            return GroupApprovalChallenge.message(
                proposalHash: proposalHash, decision: decision, approverUUID: approverUUID, nonce: nonce)
        case "GroupProposalEvent":
            var message = Data(GroupProposalEvent.hashDomainSeparator.utf8)
            message.append(try CanonicalPayloadEncoder.data(for: try JSONDecoder().decode(GroupProposalEvent.self, from: encoded)))
            return message
        case "GroupDisplayName":
            let input = try JSONDecoder().decode([String: String].self, from: encoded)
            return Data(GroupNameFolding.fold(input["displayName"] ?? "").utf8)
        case "GroupContract":
            // Not from the file: what the code says now.
            return try groupJSON(groupContractObject())
        default:
            throw NSError(domain: "InteropFixturesV1", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown type \(type)"])
        }
    }
}
