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
//    GroupRoleAgreementTemplate, GroupRoleAgreementTemplateRefused
//                                 an Agreement template carrying a `groupRole`
//                                 condition, as sorted-key JSON; the verdict is
//                                 `valid`, a GroupRoleConditionFault code, or
//                                 `undecodable`
//  The ledger types are in InteropFixturesV1GroupLedgerCases.swift.
//

import Foundation
import XCTest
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
            ownerRoleID: TestRole.owner.rawValue,
            sealedAt: groupSealedAt,
            timeZoneID: "Europe/Oslo",
            initialRoles: .closed([
                GroupRole(id: TestRole.student, labels: ["nb-NO": "Student", "en-US": "Student"]),
                GroupRole(id: TestRole.researcher, labels: ["nb-NO": "Forsker", "en-US": "Researcher"]),
            ]),
            purposePrefix: "purpose://test.interop-group.",
            founders: [alice.descriptor, bob.descriptor],
            custodianKey: custodian.descriptor,
            cellOwnerKey: groupCellOwner.descriptor,
            keyCustody: .softwareTestKeyAllowed,
            messages: try GroupMessageTable(validating: [
                "requires.all": "alle eiere",
                "proposal.rule": "«{rule}» krever {requires}. {approved} har godkjent.",
            ]),
            locale: "nb-NO",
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

    /// The node directory's keys, who may call each, and its template under
    /// each creation policy. `access`: `open` before any Agreement,
    /// `agreement` through the template's grants, `agreementWhileCreationOpen`
    /// granted only while creation is not closed, `nodeOwner` on the node
    /// owner's own proof and never granted. GroupDirectoryTests holds the
    /// live directory to it.
    static func groupDirectoryContractObject() -> [String: Any] {
        func row(_ method: String, _ permission: String, _ access: String) -> [String: Any] {
            ["method": method, "permission": permission, "access": access]
        }
        var keys: [String: Any] = [:]
        for key in GroupDirectoryContract.openKeys { keys[key] = row("get", "r---", "open") }
        for key in GroupDirectoryContract.readKeys { keys[key] = row("get", "r---", "agreement") }
        for key in GroupDirectoryContract.writeKeys { keys[key] = row("set", "-w--", "agreement") }
        for key in GroupDirectoryContract.creationKeys { keys[key] = row("set", "-w--", "agreementWhileCreationOpen") }
        for key in GroupDirectoryContract.nodeOwnerReads { keys[key] = row("get", "r---", "nodeOwner") }
        for key in GroupDirectoryContract.nodeOwnerWrites {
            keys[key] = row("set", GroupDirectoryCell.nodeOwnerMutationAccess, "nodeOwner")
        }
        var admission: [String: Any] = [:]
        for (name, policy) in groupDirectoryCreationPolicies {
            admission[name] = [
                "policy": GroupDirectoryCell.admissionPolicy(creation: policy).rawValue,
                "grants": GroupDirectoryCell.templateGrants(creation: policy)
                    .map { "\($0.keypath):\($0.permission.permissionString)" }.sorted(),
            ] as [String: Any]
        }
        return [
            "label": GroupDirectoryContract.label,
            "cellName": GroupNames.directoryCellName,
            "keys": keys,
            "admissionCondition": [
                "type": "lookup",
                "keypath": GroupDirectoryCell.admissionCondition.keypath,
                "expectedValue": true,
            ] as [String: Any],
            "admission": admission,
        ]
    }

    /// The creation policies the directory's contract is stated for, by the
    /// name the contract gives each.
    static let groupDirectoryCreationPolicies: [(String, GroupCreationPolicy)] = [
        ("closed", .closed),
        ("nodeOwnerApproval", .nodeOwnerApproval(maxGroupsPerCreator: 5)),
        ("credential", .credential(type: "CreatorCredential", trustContext: "group-creators", maxGroupsPerCreator: 5)),
    ]

    /// An Agreement template a consumer publishes: one `groupRole`
    /// condition on the interop group's role `staff`, read from the
    /// requester's own identity, for the node owner's trust context
    /// `house.staff`. Every uuid is fixed.
    static func groupRoleTemplateObject(definition: GroupDefinition) throws -> [String: Any] {
        let owner = try JSONDecoder().decode(Identity.self, from: try groupJSON([
            "uuid": "0D9A0000-0000-4000-8000-0000000C0A51", "displayName": "consumer",
        ]))
        let template = Agreement(owner: owner)
        template.uuid = "0D9A0000-0000-4000-8000-0000000C0A52"
        template.name = "House staff"
        template.signatories = []
        template.duration = 3600
        var grant = Grant("Change the staff list", keypath: "staff.change", permission: "-w--")
        grant.uuid = "0D9A0000-0000-4000-8000-0000000C0A53"
        grant.permission.uuid = "0D9A0000-0000-4000-8000-0000000C0A54"
        var condition = GroupRoleCondition(
            name: "house.staff", anchor: definition.anchor, issuerDID: try definition.issuerDID(),
            role: "w5e8r2t6y0ua", credentialType: definition.credentialType,
            credentialKeypath: "identity.claims.house_staff", trustContextID: "house.staff")
        condition.uuid = "0D9A0000-0000-4000-8000-0000000C0A55"
        template.conditions = [condition]
        template.grants = [grant]
        return try groupObject(try JSONEncoder().encode(template))
    }

    /// What a runtime makes of an Agreement template with `groupRole`
    /// conditions: `undecodable` when it does not decode as an Agreement
    /// whose conditions are all `groupRole`, the first condition's fault
    /// code, or `valid`.
    static func groupRoleTemplateVerdict(_ data: Data) -> String {
        guard let template = try? JSONDecoder().decode(Agreement.self, from: data),
              template.conditions.isEmpty == false else {
            return "undecodable"
        }
        let conditions = template.conditions.compactMap { $0 as? GroupRoleCondition }
        guard conditions.count == template.conditions.count else { return "undecodable" }
        return conditions.compactMap(\.fault).first?.rawValue ?? "valid"
    }

    /// The keys, grants and codes of the three cells. Nothing here names a
    /// group.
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
                if let wider = code.unwordedFallsBackTo {
                    // Not worded by a group that words `wider`: its words for that.
                    entry["unwordedFallsBackTo"] = wider.rawValue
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
            "directory": groupDirectoryContractObject(),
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
             { $0["founders"] = [($0["founders"] as! [Any])[0]]; $0["ownershipTemplateID"] = OwnershipAgreement.allTwo.templateID }),
            ("unknown-message-code", "A sentence for a code no cell says.",
             { $0["messages"] = ["journal.deleted": "x"] }),
            ("unknown-placeholder", "A sentence that uses a placeholder its code does not have.",
             { $0["messages"] = ["owner.since": "since {when}"] }),
            ("catalogue-duplicate-role", "One role id twice in a closed catalogue.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": "a", "labels": ["en": "A"]], ["id": "a", "labels": ["en": "B"]]]] as [String: Any] }),
            ("display-name-too-long", "One letter with 120 combining marks: one character to a reader, 121 code points. Lengths are counted in code points.",
             { $0["displayName"] = "x" + String(repeating: "\u{0301}", count: 120) }),
            ("display-name-invisible", "A Hangul filler (U+3164) after the name: it shows nothing, and is neither white space nor a format character.",
             { $0["displayName"] = "Interop Group\u{3164}" }),
            ("display-name-too-new", "A character assigned in Unicode 16.0 (U+1FADC). Refused by a runtime that knows it and by one that does not.",
             { $0["displayName"] = "Interop Group \u{1FADC}" }),
            ("display-name-joiner-first", "A zero width joiner that joins nothing.",
             { $0["displayName"] = "\u{200D}Interop Group" }),
            ("role-id-joiner", "A role id is an identifier: no joiner in it.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": "stu\u{200C}dent", "labels": ["en": "Student"]]]] as [String: Any] }),
            ("catalogue-single-label", "One label for a whole role: the format before iteration 6. A role has labels per language.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": TestRole.student, "label": "Student"]]] as [String: Any] }),
            ("catalogue-duplicate-label", "Two roles with the same label in one language, compared as display names are (case folded).",
             { $0["initialRoles"] = ["mode": "closed", "roles": [
                 ["id": TestRole.student, "labels": ["nb-NO": "Student", "en-US": "Student"]],
                 ["id": TestRole.researcher, "labels": ["nb-NO": "STUDENT", "en-US": "Researcher"]],
             ]] as [String: Any] }),
            ("catalogue-duplicate-shown-label", "Two roles that read the same once the fallback order is applied: one labelled in nb-NO, the other only in nb (and en-US). A reader in nb-NO sees Student twice.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [
                 ["id": TestRole.student, "labels": ["nb-NO": "Student"]],
                 ["id": TestRole.researcher, "labels": ["nb": "Student", "en-US": "Pupil"]],
             ]] as [String: Any] }),
            ("catalogue-duplicate-label-key-case", "A label under NB-NO: a key in another case is another key, and shown through the last fallback it reads as the other role's label.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [
                 ["id": TestRole.student, "labels": ["nb-NO": "Student"]],
                 ["id": TestRole.researcher, "labels": ["NB-NO": "Student"]],
             ]] as [String: Any] }),
            ("catalogue-invalid-and-duplicate-label", "One role with a label that duplicates another role's and a label with a leading space: every label is checked before any two are compared, so the bad label decides, in every runtime and on every run.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [
                 ["id": TestRole.student, "labels": ["nb-NO": "Student"]],
                 ["id": TestRole.researcher, "labels": ["nb-NO": "Student", "en-US": " x"]],
             ]] as [String: Any] }),
            ("catalogue-label-locale", "A label under a key that is not a language tag.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": TestRole.student, "labels": ["nb_NO": "Student"]]]] as [String: Any] }),
            ("catalogue-no-labels", "A role with no label at all.",
             { $0["initialRoles"] = ["mode": "closed", "roles": [["id": TestRole.student, "labels": [String: String]()]]] as [String: Any] }),
            ("locale-invalid", "The group's language is a language tag: two or three ASCII letters, then subtags.",
             { $0["locale"] = "norsk" }),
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

        // The host's definition template (CellScaffold
        // Deployment/config/group-entity/informasjonssystemer.group.json.template,
        // copied byte for byte into Fixtures/), with this fixture's keys and
        // genesis window filled in: what a deploy writes is read the same in
        // every runtime.
        do {
            let templateURL = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
                .appendingPathComponent("GroupEntity/Fixtures/informasjonssystemer.group.json.template")
            var text = String(decoding: try Data(contentsOf: templateURL), as: UTF8.self)
            let founder = try XCTUnwrap((fileObject["founders"] as? [[String: Any]])?.first)
            let custodian = try XCTUnwrap(fileObject["custodianKey"] as? [String: Any])
            let cellOwner = try XCTUnwrap(fileObject["cellOwnerKey"] as? [String: Any])
            let fills: [(String, Any?)] = [
                ("FOUNDER_1_DISPLAY_NAME", founder["displayName"] ?? "Alice"),
                ("FOUNDER_1_PUBLIC_KEY", founder["publicKey"]), ("FOUNDER_1_UUID", founder["uuid"]),
                ("CUSTODIAN_PUBLIC_KEY", custodian["publicKey"]), ("CUSTODIAN_UUID", custodian["uuid"]),
                ("CELL_OWNER_PUBLIC_KEY", cellOwner["publicKey"]), ("CELL_OWNER_UUID", cellOwner["uuid"]),
                ("GENESIS_OPEN_UNTIL", fileObject["genesisOpenUntil"]),
            ]
            for (name, value) in fills {
                let filled = try XCTUnwrap(value as? String, name)
                text = text.replacingOccurrences(of: "@@HAVEN_DEPLOY:\(name)@@", with: filled)
            }
            XCTAssertFalse(text.contains("@@HAVEN_DEPLOY:"), "a placeholder in the host template is not filled")
            let data = Data(text.utf8)
            let hosted = try GroupDefinition.decode(data)
            cases.append(groupCase("group.definition-validate.host-template", type: "GroupDefinition",
                description: "The group host's definition template for Informasjonssystemer, as CellScaffold ships it, with this fixture's founder, custodian key, cell owner key and genesis window filled in. Ids that mean nothing, labels per language, the group's own sentences.",
                encoded: data, canonical: try hosted.canonicalFileData(), verdict: groupDefinitionVerdict(data),
                related: [
                    "definitionHashBase64": try hosted.definitionHash().base64EncodedString(),
                    "expectedSealHashBase64": try hosted.expectedSealHash().base64EncodedString(),
                    "groupEndpoint": hosted.names.groupEndpoint,
                    "vaultEndpoint": hosted.names.vaultEndpoint,
                ]))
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
                related: ["allowsStudent": String(catalogue.allows(TestRole.student)), "allowsModerator": String(catalogue.allows(TestRole.moderator.rawValue))]))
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

        // The group role condition in an Agreement template.
        let roleTemplate = try groupRoleTemplateObject(definition: definition)
        let roleTemplateData = try groupJSON(roleTemplate)
        cases.append(groupCase("group.role-condition.valid", type: "GroupRoleAgreementTemplate",
            description: "An Agreement template with one condition of type groupRole: the group's anchor and issuer DID, the role staff, the group's credential type, the requester's own keypath and the trust context house.staff. A runtime decodes it and finds the condition checkable; it is met only while the node owner lists the issuer for house.staff in TrustedIssuers.",
            encoded: roleTemplateData, canonical: roleTemplateData,
            verdict: groupRoleTemplateVerdict(roleTemplateData),
            related: [
                "conditionType": ConditionType.groupRole.rawValue,
                "issuerDID": try definition.issuerDID(),
                "trustContextID": "house.staff",
            ]))
        // A keypath with white space at its ends is trimmed before it is
        // judged: still the requester's own, and the template is kept as
        // written.
        var padded = roleTemplate
        var paddedConditions = try XCTUnwrap(padded["conditions"] as? [[String: Any]])
        var paddedCondition = try XCTUnwrap(paddedConditions[0]["condition"] as? [String: Any])
        paddedCondition["credentialKeypath"] = " identity.claims.house_staff\n"
        paddedConditions[0]["condition"] = paddedCondition
        padded["conditions"] = paddedConditions
        let paddedData = try groupJSON(padded)
        cases.append(groupCase("group.role-condition.keypath-padded", type: "GroupRoleAgreementTemplate",
            description: "The valid template with white space at both ends of credentialKeypath. The keypath is judged and read trimmed, so the condition is checkable; the field is encoded as written.",
            encoded: paddedData, canonical: paddedData, verdict: groupRoleTemplateVerdict(paddedData)))
        let roleRefused: [(String, String, (inout [String: Any]) -> Void)] = [
            ("invalid-anchor", "An anchor id that is not an anchor.",
             { $0["organizationAnchorID"] = "Interop Group" }),
            ("issuer-not-did-key", "An issuer that is not a did:key.",
             { $0["issuerDID"] = "did:web:interop.example" }),
            ("issuer-bare-did-key", "The did:key: prefix and nothing after it.",
             { $0["issuerDID"] = "did:key:" }),
            ("role-missing", "An empty role.",
             { $0["role"] = "" }),
            ("role-blank", "A role of white space only: not a role id. Nothing is trimmed.",
             { $0["role"] = " \t " }),
            ("role-word", "A role given as a word, not as an id that means nothing.",
             { $0["role"] = "staff" }),
            ("role-padded", "A role id with white space at its end: compared as written, so refused.",
             { $0["role"] = "w5e8r2t6y0ua " }),
            ("role-non-ascii", "A role id of the right length with a letter outside ASCII.",
             { $0["role"] = "w5e8r2t6y0u\u{00E5}" }),
            ("keypath-not-requesters", "A credential read from the target, not from the requester's own identity.",
             { $0["credentialKeypath"] = "target.claims.house_staff" }),
            ("keypath-bare-identity", "The identity. prefix and nothing after it, once trimmed.",
             { $0["credentialKeypath"] = " identity. " }),
            ("trust-context-missing", "An empty trust context: no node owner's listing can apply.",
             { $0["trustContextID"] = "" }),
            ("trust-context-absent", "No trust context at all. The condition does not decode, and neither does the template.",
             { $0["trustContextID"] = nil }),
        ]
        func withRoleCondition(_ change: (inout [String: Any]) -> Void) throws -> Data {
            var template = roleTemplate
            var conditions = try XCTUnwrap(template["conditions"] as? [[String: Any]])
            var condition = try XCTUnwrap(conditions[0]["condition"] as? [String: Any])
            change(&condition)
            conditions[0]["condition"] = condition
            template["conditions"] = conditions
            return try groupJSON(template)
        }
        for (name, text, change) in roleRefused {
            let data = try withRoleCondition(change)
            cases.append(groupCase("group.role-condition.\(name)", type: "GroupRoleAgreementTemplateRefused",
                description: text, encoded: data, canonical: data, verdict: groupRoleTemplateVerdict(data)))
        }
        var unknownType = roleTemplate
        var typed = try XCTUnwrap(unknownType["conditions"] as? [[String: Any]])
        typed[0]["type"] = "groupRoles"
        unknownType["conditions"] = typed
        let unknownTypeData = try groupJSON(unknownType)
        cases.append(groupCase("group.role-condition.unknown-type", type: "GroupRoleAgreementTemplateRefused",
            description: "A condition type no runtime knows. The template does not decode.",
            encoded: unknownTypeData, canonical: unknownTypeData, verdict: groupRoleTemplateVerdict(unknownTypeData)))

        // The contract.
        let contract = try groupJSON(groupContractObject())
        cases.append(groupCase("group.contract", type: "GroupContract",
            description: "Keys, grants, refusal codes, sentence codes and their placeholders for the group cell and the vault cell, and the node directory's keys, who may call each and its Agreement template under each creation policy. A group's cell names are not part of it: they come from each group's definition. The directory's name is fixed.",
            encoded: contract, canonical: contract, verdict: "valid"))

        // The membership cell: its keys, its template and its condition.
        let membership = try groupJSON(try groupMembershipContractObject())
        cases.append(groupCase("group.membership-contract", type: "GroupMembershipContract",
            description: "The membership cell moderators admit and remove members through, and holders read their own roles through (label myRole, key state): its keys, the grants and the one condition of its Agreement template, and the verdicts of its checks. The template's condition (admission.agreement) admits a moderator or a holder of a credential the group issued to the requester's key; every moderator key asks admission.admitted again, and state asks for a credential again. `issued` is what the group issued: each credential's credentialSubject.id (a did:key) and whether it is revoked. `holder` is the holder check: the did:key of the presented key is the subject of an issued credential, revoked or not; the key decides, the uuid and the label take no part. `agreementAdmitted` is admission.agreement in a ready group: membershipAdmitted or holder. `membershipAdmitted` is admission.admitted: a member of the policy in force holding a role a rule naming membership.admit or membership.revoke requires, matched on uuid, key, algorithm and curve, in a policy that names its member role; a wildcard rule names neither. `groupAdmitted` is the group cell's condition in a ready group: a member holding the owner role. Its contract is group.contract, unchanged.",
            encoded: membership, canonical: membership, verdict: "valid"))

        cases.append(contentsOf: try groupLabelCases(definition: definition))
        return cases
    }

    // MARK: The membership cell (iteration 6, access-in-agreement)

    struct MembershipConditionRow {
        var policy: String
        var presented: String
        /// The membership cell's condition, as stated here.
        var membership: Bool
        /// The group cell's condition in a ready group, as stated here.
        var group: Bool
        /// The holder check (`state`, and the template's condition), as
        /// stated here: a credential the group issued names the key.
        var holder: Bool
        /// The template's condition (`admission.agreement`), as stated
        /// here: `membership` or `holder`.
        var agreement: Bool
    }

    /// A credential the group issued, as the holder check reads it: its
    /// subject's did:key. `revoked` is said, and the check does not read it.
    struct IssuedCredential {
        var subject: String
        var revoked: Bool
    }

    /// Policies, descriptors and the verdicts both cells' conditions must
    /// reach. The verdicts are stated, not computed: GroupMembershipCellTests
    /// holds the code to them.
    static func membershipConditionInputs() throws -> (
        policies: [String: GovernancePolicy],
        presented: [String: IdentityPublicKeyDescriptor],
        issued: [IssuedCredential],
        rows: [MembershipConditionRow]
    ) {
        let since = "2026-10-01T00:00:00Z"
        let anchorID = "entity:interop-membership"
        let ownersOnly = try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [alice.descriptor], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, validFrom: since)
        let moderated = try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [alice.descriptor], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: since, moderators: [carol.descriptor])
        let noModerators = try GovernancePolicy.ownerGroup(
            policyID: anchorID, owners: [alice.descriptor], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: since, admitsMembers: true)
        // Every rule a wildcard: no rule names membership.*, so nobody is
        // let into the membership cell, owners included.
        var wildcard = ownersOnly
        wildcard.rules = wildcard.rules.map { rule in
            var changed = rule
            changed.actionClasses = [GovernancePolicyEvaluator.wildcardActionClass]
            return changed
        }
        let moderator = carol.descriptor
        func variant(uuid: String? = nil, label: String? = nil, key: IdentityPublicKeyDescriptor? = nil) -> IdentityPublicKeyDescriptor {
            IdentityPublicKeyDescriptor(
                uuid: uuid ?? moderator.uuid, displayName: label ?? moderator.displayName,
                publicKey: (key ?? moderator).publicKey, algorithm: (key ?? moderator).algorithm,
                curveType: (key ?? moderator).curveType)
        }
        let presented: [String: IdentityPublicKeyDescriptor] = [
            "owner": alice.descriptor,
            "moderator": moderator,
            "stranger": mallory.descriptor,
            // The moderator's key under another uuid, and the moderator's
            // uuid with another key: neither is the moderator.
            "moderator-other-uuid": variant(uuid: bob.uuid),
            "moderator-other-key": variant(key: mallory.descriptor),
            // A label is no key: the moderator under another name is still
            // the moderator.
            "moderator-relabelled": variant(label: "Carol the Moderator"),
            // Bob holds a credential the group issued and no role in any
            // policy. Under his uuid with another key he holds nothing.
            "holder": bob.descriptor,
            "holder-other-key": IdentityPublicKeyDescriptor(
                uuid: bob.uuid, displayName: bob.descriptor.displayName, publicKey: mallory.descriptor.publicKey,
                algorithm: mallory.descriptor.algorithm, curveType: mallory.descriptor.curveType),
        ]
        // What the group issued: one credential to Bob, and one to Carol
        // that is revoked. A revoked credential is still the holder's
        // (`credentials.mine` lists it, and «Mine roller» shows it revoked).
        func did(_ party: Party) throws -> String {
            try IdentityLinkProtocolService.identity(from: party.descriptor).did()
        }
        let issued = [
            IssuedCredential(subject: try did(bob), revoked: false),
            IssuedCredential(subject: try did(carol), revoked: true),
        ]
        func row(_ policy: String, _ presented: String, membership: Bool, group: Bool, holder: Bool) -> MembershipConditionRow {
            MembershipConditionRow(
                policy: policy, presented: presented, membership: membership, group: group,
                holder: holder, agreement: membership || holder)
        }
        let rows = [
            row("owners-only", "owner", membership: false, group: true, holder: false),
            row("owners-only", "moderator", membership: false, group: false, holder: true),
            row("owners-only", "stranger", membership: false, group: false, holder: false),
            row("owners-only", "holder", membership: false, group: false, holder: true),
            row("moderated", "owner", membership: true, group: true, holder: false),
            row("moderated", "moderator", membership: true, group: false, holder: true),
            row("moderated", "stranger", membership: false, group: false, holder: false),
            row("moderated", "moderator-other-uuid", membership: false, group: false, holder: true),
            row("moderated", "moderator-other-key", membership: false, group: false, holder: false),
            row("moderated", "moderator-relabelled", membership: true, group: false, holder: true),
            row("moderated", "holder", membership: false, group: false, holder: true),
            row("moderated", "holder-other-key", membership: false, group: false, holder: false),
            row("no-moderators", "owner", membership: true, group: true, holder: false),
            row("no-moderators", "moderator", membership: false, group: false, holder: true),
            row("wildcard", "owner", membership: false, group: true, holder: false),
            row("wildcard", "holder", membership: false, group: false, holder: true),
        ]
        return (
            ["owners-only": ownersOnly, "moderated": moderated, "no-moderators": noModerators, "wildcard": wildcard],
            presented, issued, rows)
    }

    /// The membership cell's keys, template and condition verdicts. Nothing
    /// here names a group.
    static func groupMembershipContractObject() throws -> [String: Any] {
        let inputs = try membershipConditionInputs()
        var policies: [String: Any] = [:]
        for (name, policy) in inputs.policies {
            policies[name] = [
                "policy": try JSONSerialization.jsonObject(with: try policy.canonicalPayloadData()),
                "policyHashBase64": try policy.policyHash().base64EncodedString(),
            ] as [String: Any]
        }
        var presented: [String: Any] = [:]
        for (name, descriptor) in inputs.presented {
            presented[name] = try descriptorObject(descriptor)
        }
        let condition = GroupMembershipCell.admissionCondition
        let expected = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: try JSONEncoder().encode(condition)) as? [String: Any])["expectedValue"]
        return [
            "membership": [
                "label": GroupMembershipContract.label,
                "holderLabel": GroupMembershipContract.holderLabel,
                "moderatorCheck": GroupMembershipContract.admission,
                "open": GroupMembershipContract.openKeys,
                "read": GroupMembershipContract.readKeys,
                "write": GroupMembershipContract.writeKeys,
                "readPermission": "r---",
                "writePermission": "-w--",
                "purposeNames": GroupMembershipContract.purposeNames,
                "actionClasses": GroupMembershipContract.actionClasses,
                "cellNameSuffix": GroupNames.membershipSuffix,
                "template": [
                    "admission": "automaticWhenConditionsMet",
                    "conditions": [["keypath": condition.keypath, "expectedValue": expected as Any]],
                ] as [String: Any],
            ] as [String: Any],
            "group": [
                "label": GroupEntityContract.label,
                "conditions": [["keypath": GroupEntityCell.admissionCondition.keypath, "expectedValue": expected as Any]],
            ] as [String: Any],
            "policies": policies,
            "presented": presented,
            "issued": inputs.issued.map { credential -> [String: Any] in
                ["credentialSubject": ["id": credential.subject], "revoked": credential.revoked]
            },
            "verdicts": inputs.rows.map { row -> [String: Any] in
                [
                    "policy": row.policy, "presented": row.presented, "membershipAdmitted": row.membership,
                    "groupAdmitted": row.group, "holder": row.holder, "agreementAdmitted": row.agreement,
                ]
            },
        ]
    }

    // MARK: Labels (iteration 6, localized-labels)

    /// A signed summary shown in a language: the input a runtime is given,
    /// and the text, fingerprint and gaps it must show. Python and Go read
    /// `group-labels.v1.json` and give the same bytes.
    static func groupLabelCases(definition: GroupDefinition) throws -> [Case] {
        var cases: [Case] = []
        let policy = try GovernancePolicy.ownerGroup(
            policyID: definition.anchor.id, owners: [alice.descriptor], agreement: .rolesOneGovernanceAll,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            validFrom: definition.sealedAt, admitsMembers: true)
        let next = try GovernancePolicy.ownerGroup(
            policyID: definition.anchor.id, version: 2, previousPolicyHash: try policy.policyHash(),
            owners: [alice.descriptor, bob.descriptor], agreement: .allTwo,
            ownerRoleID: TestRole.owner, moderatorRoleID: TestRole.moderator, memberRoleID: TestRole.member,
            evidence: [PolicyEvidenceReference(kind: OwnershipAgreement.evidenceKind, reference: OwnershipAgreement.allTwo.templateID)],
            validFrom: "2026-10-02T00:00:00Z", moderators: [mallory.descriptor], admitsMembers: true)
        let aliceDID = try IdentityLinkProtocolService.identity(from: alice.descriptor).did()
        let names = [alice.uuid: "Alice", bob.uuid: "Bob", aliceDID: "Alice"]
        func credential(role: String, cohort: String?, via: OrganizationRoleCredential.AdmissionRoute?) throws -> VCClaim {
            try OrganizationRoleCredential.unsigned(
                organizationAnchorID: definition.anchor.id, credentialType: definition.credentialType,
                custodian: definition.custodianKey, subject: alice.descriptor, role: role, cohort: cohort,
                validUntil: "2027-06-30T21:59:59Z", policyHash: try policy.policyHash(),
                issuedAt: Date(timeIntervalSince1970: 1_790_000_000), memberRoleID: TestRole.member.rawValue,
                admittedVia: via)
        }
        let display = definition.displayName
        let roleIssue = OrganizationRoleCredential.summary(
            of: try credential(role: TestRole.researcher, cohort: "H2026", via: nil), displayName: display)
        let unknownRole = OrganizationRoleCredential.summary(
            of: try credential(role: TestRole.alumnus, cohort: nil, via: nil), displayName: display)
        let memberAdmit = OrganizationRoleCredential.summary(
            of: try credential(role: TestRole.member.rawValue, cohort: nil, via: .moderator), displayName: display)
        let list = OrganizationRoleStatusList(
            organizationAnchorID: definition.anchor.id, issuerDID: "did:key:interop", sequence: 3,
            issuedAt: definition.sealedAt, revokedCredentialIDs: ["urn:uuid:0000-a1", "urn:uuid:0000-b2"])
        let revoke = list.summary(displayName: display, newlyRevoked: ["urn:uuid:0000-b2", "urn:uuid:0000-a1"])
        let revokeOne = OrganizationRoleStatusList(
            organizationAnchorID: definition.anchor.id, issuerDID: "did:key:interop", sequence: 2,
            issuedAt: definition.sealedAt, revokedCredentialIDs: ["urn:uuid:0000-a1"]
        ).summary(displayName: display, newlyRevoked: ["urn:uuid:0000-a1"])
        let credentials = ["urn:uuid:0000-a1": GroupSummaryCredential(roleID: TestRole.student, holder: aliceDID)]
        let amend = GovernancePolicyAmendment.summary(replacing: policy, with: next)
        let catalogue = OrganizationSummary(code: .catalogue, args: [
            "version": .text("2"), "roles": .list([TestRole.student, TestRole.researcher, TestRole.alumnus]),
        ]).encoded()
        let open = OrganizationSummary(code: .catalogueOpen, args: ["version": .text("3")]).encoded()
        let genesis = OrganizationSummary(code: .statusListGenesis).encoded()

        // (name, description, summary, locale, policy, next policy, now, journal)
        let items: [(String, String, String, String, GovernancePolicy?, GovernancePolicy?, String?, Bool)] = [
            ("role-issue.nb", "A role with a cohort, in the group's language.", roleIssue, "nb-NO", policy, nil, nil, false),
            ("role-issue.en", "The same summary in English: the same fingerprint.", roleIssue, "en-US", policy, nil, nil, false),
            ("role-issue.fallback", "A language no label has: the fallback order, and every label reported as a gap.", roleIssue, "de-DE", policy, nil, nil, false),
            ("role-unknown", "A role no label names: a placeholder with a fingerprint of the id, and a gap.", unknownRole, "nb-NO", policy, nil, nil, false),
            ("member-admit", "A membership: the member role named by its place in the policy, and how the member was admitted.", memberAdmit, "nb-NO", policy, nil, nil, false),
            ("role-revoke", "A revocation: one credential the reader knows, one it does not.", revoke, "en-US", policy, nil, nil, false),
            ("status-list-genesis", "The empty status list at genesis.", genesis, "nb-NO", nil, nil, nil, false),
            ("policy-amend", "An amendment that adds an owner and a moderator and switches template: every change is said.", amend, "nb-NO", policy, next, nil, false),
            ("catalogue", "A catalogue proposal, named from the proposed catalogue; a role it does not label gets a placeholder.", catalogue, "nb-NO", nil, nil, nil, false),
            ("catalogue-open", "An open catalogue proposal.", open, "en-US", nil, nil, nil, false),
            ("unknown", "A summary that is a sentence, not a code: never shown as given.", "Gruppa gir rollen «student» til Alice.", "nb-NO", nil, nil, nil, false),
            ("role-revoke.one", "A revocation of one credential: said as the role it was, not as a count.", revokeOne, "nb-NO", policy, nil, nil, false),
            ("policy-amend.today", "The same amendment read on the day the proposed policy gives the roles from: said as today. Nothing signed changes.", amend, "nb-NO", policy, next, "2026-10-02T09:30:00Z", false),
            ("policy-amend.after", "The same amendment read days after it was proposed: nobody gets a role before it is signed, so the day the proposed policy gives (its validFrom, already past) is said as today. Nothing signed changes.", amend, "nb-NO", policy, next, "2026-10-05T09:30:00Z", false),
            ("policy-amend.journal", "The same amendment as a line of the group's journal: names without their identity, no dates, no version line.", amend, "nb-NO", policy, next, nil, true),
        ]
        for (name, text, summary, locale, current, proposed, now, journal) in items {
            var input: [String: Any] = [
                "payloadSummary": summary,
                "locale": locale,
                "catalogue": try JSONSerialization.jsonObject(with: try CanonicalPayloadEncoder.data(for: definition.initialRoles)),
                "names": names,
                "credentials": credentials.mapValues { ["roleID": $0.roleID, "holder": $0.holder] },
                "timeZoneID": definition.timeZoneID,
            ]
            if let current { input["policy"] = try JSONSerialization.jsonObject(with: try current.canonicalPayloadData()) }
            if let proposed { input["nextPolicy"] = try JSONSerialization.jsonObject(with: try proposed.canonicalPayloadData()) }
            if let now { input["now"] = now }
            if journal { input["journal"] = true }
            let data = try groupJSON(input)
            cases.append(groupCase("group.summary-text.\(name)", type: "GroupSummaryText", description: text,
                encoded: data, canonical: try groupSummaryTextCanonical(data), verdict: "valid",
                related: ["fingerprint": GroupLabels.fingerprint(summary)]))
        }
        // A catalogue proposal that swaps two labels: the ids stay, so the
        // roles sentence alone reads as no change. Each relabelled role is
        // said with its label in force and its proposed label.
        let relabelled = GroupRoleCatalogue.closed([
            GroupRole(id: TestRole.student, labels: ["nb-NO": "Forsker", "en-US": "Researcher"]),
            GroupRole(id: TestRole.researcher, labels: ["nb-NO": "Student", "en-US": "Student"]),
        ])
        let relabel = OrganizationSummary(code: .catalogue, args: [
            "version": .text("2"), "roles": .list([TestRole.student, TestRole.researcher]),
        ]).encoded()
        let relabelInput: [String: Any] = [
            "payloadSummary": relabel,
            "locale": "nb-NO",
            "catalogue": try JSONSerialization.jsonObject(with: try CanonicalPayloadEncoder.data(for: relabelled)),
            "previousCatalogue": try JSONSerialization.jsonObject(with: try CanonicalPayloadEncoder.data(for: definition.initialRoles)),
            "names": names,
            "credentials": [String: Any](),
            "timeZoneID": definition.timeZoneID,
        ]
        let relabelData = try groupJSON(relabelInput)
        cases.append(groupCase("group.summary-text.catalogue-relabel", type: "GroupSummaryText",
            description: "A catalogue proposal that swaps two roles' labels: each role whose label changes is said, old and new, so the swap never reads as no change.",
            encoded: relabelData, canonical: try groupSummaryTextCanonical(relabelData), verdict: "valid",
            related: ["fingerprint": GroupLabels.fingerprint(relabel)]))
        return cases
    }

    /// The shown text of a `GroupSummaryText` case, as canonical JSON:
    /// code (null when unreadable), text, display, fingerprint, and gaps
    /// (kind, id, locale, shownLocale or null), in the order found.
    static func groupSummaryTextCanonical(_ encoded: Data) throws -> Data {
        guard let input = try JSONSerialization.jsonObject(with: encoded) as? [String: Any],
              let summary = input["payloadSummary"] as? String,
              let locale = input["locale"] as? String,
              let catalogueObject = input["catalogue"],
              let timeZoneID = input["timeZoneID"] as? String else {
            throw NSError(domain: "InteropFixturesV1", code: 4, userInfo: [NSLocalizedDescriptionKey: "bad summary text input"])
        }
        func decoded<T: Decodable>(_ type: T.Type, _ object: Any?) throws -> T? {
            guard let object else { return nil }
            return try JSONDecoder().decode(type, from: try JSONSerialization.data(withJSONObject: object))
        }
        var credentials: [String: GroupSummaryCredential] = [:]
        for (id, value) in input["credentials"] as? [String: [String: String]] ?? [:] {
            credentials[id] = GroupSummaryCredential(roleID: value["roleID"] ?? "", holder: value["holder"] ?? "")
        }
        let context = GroupSummaryContext(
            locale: locale,
            catalogue: try XCTUnwrap(try decoded(GroupRoleCatalogue.self, catalogueObject)),
            policy: try decoded(GovernancePolicy.self, input["policy"]),
            nextPolicy: try decoded(GovernancePolicy.self, input["nextPolicy"]),
            names: input["names"] as? [String: String] ?? [:],
            credentials: credentials,
            timeZoneID: timeZoneID,
            previousCatalogue: try decoded(GroupRoleCatalogue.self, input["previousCatalogue"]),
            now: input["now"] as? String,
            journal: input["journal"] as? Bool ?? false)
        let shown = GroupLabels.shipped.render(summary, context: context)
        let output: [String: Any] = [
            "code": shown.code.map { $0 as Any } ?? NSNull(),
            "text": shown.text,
            "display": shown.display,
            "fingerprint": shown.fingerprint,
            "gaps": shown.gaps.map { gap -> [String: Any] in
                ["kind": gap.kind.rawValue, "id": gap.id, "locale": gap.locale,
                 "shownLocale": gap.shownLocale.map { $0 as Any } ?? NSNull()]
            },
        ]
        return try groupJSON(output)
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
        case "GroupSummaryText":
            return try groupSummaryTextCanonical(encoded)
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
        case "GroupRoleAgreementTemplate":
            // Decoded as an Agreement and encoded again: the same bytes.
            guard groupRoleTemplateVerdict(encoded) == "valid" else {
                throw NSError(domain: "InteropFixturesV1", code: 3, userInfo: [NSLocalizedDescriptionKey: "a valid role template is refused"])
            }
            return try groupJSON(try groupObject(try JSONEncoder().encode(try JSONDecoder().decode(Agreement.self, from: encoded))))
        case "GroupRoleAgreementTemplateRefused":
            guard groupRoleTemplateVerdict(encoded) != "valid" else {
                throw NSError(domain: "InteropFixturesV1", code: 3, userInfo: [NSLocalizedDescriptionKey: "a refused role template is valid"])
            }
            return encoded
        case "GroupContract":
            // Not from the file: what the code says now.
            return try groupJSON(groupContractObject())
        case "GroupMembershipContract":
            // Not from the file: what the code says now. The stated
            // verdicts are held to the code in GroupMembershipCellTests.
            return try groupJSON(try groupMembershipContractObject())
        default:
            throw NSError(domain: "InteropFixturesV1", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unknown type \(type)"])
        }
    }
}
