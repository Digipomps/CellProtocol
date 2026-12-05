// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
@testable import CellBase

// The definition of a group, as data (design §3.3, §4, §6, §9).
//   seal hash from the definition alone  testExpectedSealHashIsDerivedFromTheDefinitionAlone
//   strict keys, no operatorKey          testFileWithOperatorKeyOrAnyUnknownKeyIsRefused
//   every field is checked               testFileThatDoesNotDecodeIsRefused, testEachTextFieldIsChecked
//   limits bound code points             testLengthLimitsCountCodePointsNotCharacters
//   invisible and too-new characters     testTextThatShowsNothingOrIsTooNewIsRefused
//   null is not absent                   testNullIsNotAbsent
//   one owner = one key                  testDuplicateFoundersAreRefused
//   group key is not the cell owner      testCustodianAsCellOwnerOrFounderIsRefused
//   genesis window                       testGenesisIsClosedUnlessTheFileOpensADatedWindow
//   a group is data                      testTheFixtureFileIsAWholeGroup, testNoGroupIsNamedInTheSources
//   same group on every start            testDefinitionHashCoversWhatMakesTheGroupAndNothingElse
//   ledger definitions                   testARecordedDefinitionCarriesNoGenesisWindow
//   many groups on one node (G7)         testTwoDefinitionsMayNotShareAnchorNameKeyOrDisplayName
//   identity manifest                    testIdentityContextsArePureAndInOrder
final class GroupDefinitionTests: GroupEntityPureTestCase {

    // MARK: Derivation

    func testExpectedSealHashIsDerivedFromTheDefinitionAlone() async throws {
        let parties = try await makeParties(founderNames: ["kjetil", "petter"])
        let definition = try makeDefinition(parties)
        let expected = try definition.expectedSealHash()

        // The same hash, built by hand from the fields of the definition.
        let policy = try GovernancePolicy.ownerGroup(
            policyID: definition.anchor.id,
            owners: definition.founders,
            agreement: .rolesOneGovernanceAll,
            ownerRoleID: OrganizationRole(rawValue: definition.ownerRoleID),
            validFrom: definition.sealedAt
        )
        let byHand = OrganizationGenesisSeal(
            anchorID: definition.anchor.id,
            displayName: definition.displayName,
            initialPolicyHash: try policy.policyHash(),
            custodianKey: definition.custodianKey,
            founders: definition.founders,
            sealedAt: definition.sealedAt
        )
        XCTAssertEqual(expected, try byHand.sealHash())
        XCTAssertEqual(try definition.initialPolicy(), policy)

        // Read back from a file, the hash is the same.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("group-definition-\(UUID().uuidString).json")
        try jsonData(definitionJSON(definition)).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        let loaded = try GroupDefinition.decode(try Data(contentsOf: url))
        XCTAssertEqual(loaded, definition)
        XCTAssertEqual(try loaded.expectedSealHash(), expected)

        // The identity vault is not an input: another identity under the
        // custodian context changes nothing.
        var replacement = try await identity("another custodian")
        XCTAssertNotEqual(try descriptor(replacement), definition.custodianKey)
        await identityVault.addIdentity(identity: &replacement, for: definition.anchor.custodianContext)
        let inVault = await identityVault.identity(for: definition.anchor.custodianContext, makeNewIfNotFound: false)
        XCTAssertEqual(inVault?.uuid, replacement.uuid)
        XCTAssertNotEqual(inVault?.uuid, definition.custodianKey.uuid)
        XCTAssertEqual(try definition.expectedSealHash(), expected)
        XCTAssertEqual(try GroupDefinition(validating: definition.draft).expectedSealHash(), expected)

        // Founder signatures are not part of the hash, and the signed seal is
        // the one policy version 1 verifies.
        var seal = try definition.unsignedSeal()
        for founder in parties.founders {
            try await seal.sign(as: founder, now: FixtureGroup.duringGenesis)
        }
        XCTAssertEqual(try seal.sealHash(), expected)
        XCTAssertNoThrow(try seal.verify(initialPolicy: try definition.initialPolicy()))

        // Every field that names the group is an input.
        func hash(_ change: (inout GroupDefinition.Draft) throws -> Void) throws -> Data {
            var draft = definition.draft
            try change(&draft)
            return try GroupDefinition(validating: draft).expectedSealHash()
        }
        let replacementKey = try descriptor(replacement)
        XCTAssertNotEqual(try hash { $0.custodianKey = replacementKey }, expected)
        XCTAssertNotEqual(try hash { $0.founders = [definition.founders[0]] }, expected)
        XCTAssertNotEqual(try hash { $0.ownershipTemplateID = OwnershipAgreement.allTwo.templateID }, expected)
        // The owner role is in policy v1, and so in the seal.
        XCTAssertNotEqual(try hash { $0.ownerRoleID = TestRole.moderator.rawValue }, expected)
        XCTAssertNotEqual(try hash { $0.sealedAt = "2026-12-02T00:00:00Z" }, expected)
        XCTAssertNotEqual(try hash { $0.anchor = try GroupAnchor(validating: "entity:another-group") }, expected)
        XCTAssertNotEqual(try hash { $0.displayName = "Another name" }, expected)

        // What does not name the group is not.
        let otherOwner = try descriptor(try await identity("another cell owner"))
        XCTAssertEqual(try hash {
            $0.cellOwnerKey = otherOwner
            $0.keyCustody = .nonExportableRequired
            $0.trust = .pinned(genesisOpenUntil: nil)
            $0.names = nil
            $0.initialRoles = .open
            $0.timeZoneID = "UTC"
            $0.purposePrefix = "purpose://other."
            $0.credentialType = "OtherCredential"
        }, expected)
        XCTAssertEqual(try hash { $0.trust = .nodeLedger }, expected)
    }

    func testNoFoundersMeansNoPolicyAndNoExpectedSeal() async throws {
        var draft = try makeDraft(try await makeParties())
        draft.founders = []
        let definition = try GroupDefinition(validating: draft)
        XCTAssertThrowsError(try definition.initialPolicy()) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .noFounders)
        }
        XCTAssertThrowsError(try definition.expectedSealHash()) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .noFounders)
        }
        XCTAssertFalse(definition.genesisIsOpen(now: FixtureGroup.duringGenesis))
    }

    // MARK: Strict keys

    func testFileWithOperatorKeyOrAnyUnknownKeyIsRefused() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let good = definitionJSON(definition)
        XCTAssertEqual(try GroupDefinition.decode(try jsonData(good)), definition)

        // The node owner is never named by configuration.
        var withOperator = good
        withOperator["operatorKey"] = descriptorJSON(try descriptor(try await identity("node-owner")))
        try assertRefused(.unknownKey("operatorKey"), withOperator)
        XCTAssertEqual(GroupDefinitionError.unknownKey("operatorKey").reasonCode, "unknown_key")

        var withExpectedHash = good
        withExpectedHash["expectedSealHash"] = "AAAA"
        try assertRefused(.unknownKey("expectedSealHash"), withExpectedHash)

        var misspelled = good
        misspelled["keycustody"] = "softwareTestKeyAllowed"
        try assertRefused(.unknownKey("keycustody"), misspelled)

        // The earlier format's switch is not read as a custody choice.
        var oldSwitch = good
        oldSwitch["allowSoftwareTestKey"] = true
        try assertRefused(.unknownKey("allowSoftwareTestKey"), oldSwitch)

        // Public keys only: a descriptor has no room for anything else.
        var custodian = descriptorJSON(definition.custodianKey)
        custodian["privateKey"] = "AAAA"
        var withPrivate = good
        withPrivate["custodianKey"] = custodian
        try assertRefused(.unknownKey("custodianKey.privateKey"), withPrivate)

        var founder = descriptorJSON(definition.founders[0])
        founder["role"] = "owner"
        var withFounderExtra = good
        withFounderExtra["founders"] = [founder]
        try assertRefused(.unknownKey("founders.role"), withFounderExtra)

        // One level down in the new objects too.
        var withThirdName = good
        withThirdName["names"] = ["group": FixtureGroup.cellName, "vault": FixtureGroup.vaultCellName, "directory": "Groups"]
        try assertRefused(.unknownKey("names.directory"), withThirdName)

        var withCatalogueExtra = good
        withCatalogueExtra["initialRoles"] = ["mode": "open", "default": TestRole.student]
        try assertRefused(.unknownKey("initialRoles.default"), withCatalogueExtra)

        var withRoleExtra = good
        withRoleExtra["initialRoles"] = ["mode": "closed", "roles": [["id": TestRole.student, "labels": ["en": "Student"], "grants": "all"]]] as [String: Any]
        try assertRefused(.unknownKey("initialRoles.roles.grants"), withRoleExtra)
    }

    func testFileThatDoesNotDecodeIsRefused() async throws {
        let good = definitionJSON(try makeDefinition(try await makeParties()))

        XCTAssertThrowsError(try GroupDefinition.decode(Data("[]".utf8))) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .notAnObject)
        }
        XCTAssertThrowsError(try GroupDefinition.decode(Data("not json".utf8))) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .notAnObject)
        }

        // Every field but the genesis window, the names and the sentences is
        // required. A file that leaves out keyCustody is not read as either
        // value.
        let optional: Set<String> = ["genesisOpenUntil", "names", "messages"]
        XCTAssertNotNil(good["keyCustody"])
        for key in good.keys.sorted() where optional.contains(key) == false {
            var missing = good
            missing[key] = nil
            try assertRefused(.undecodable, missing)
        }

        var unknownCustody = good
        unknownCustody["keyCustody"] = "softwareKeyAllowed"
        try assertRefused(.undecodable, unknownCustody)

        var badTemplate = good
        badTemplate["ownershipTemplateID"] = "one-owner-decides-everything"
        try assertRefused(.unknownOwnershipTemplate("one-owner-decides-everything"), badTemplate)

        var badSealedAt = good
        badSealedAt["sealedAt"] = "1 December 2026"
        try assertRefused(.invalidDate(field: "sealedAt"), badSealedAt)

        var badWindow = good
        badWindow["genesisOpenUntil"] = "soon"
        try assertRefused(.invalidDate(field: "genesisOpenUntil"), badWindow)
    }

    func testEachTextFieldIsChecked() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)
        let good = definitionJSON(definition)

        for anchor in ["ifi-informasjonssystemer", "entity:AB", "entity:ab", "entity:-abc", "entity:abc-",
                       "entity:with space", "entity:" + String(repeating: "a", count: 49), "Entity:abc",
                       "entity:abc:custodian", "entity:æøå"] {
            var bad = good
            bad["anchorID"] = anchor
            try assertRefused(.invalidAnchor, bad)
        }

        var sameNames = good
        sameNames["names"] = ["group": "TheGroup", "vault": "thegroup"]
        try assertRefused(.invalidNames(.cellNamesCollide), sameNames)
        var slashName = good
        slashName["names"] = ["group": "The/Group", "vault": "TheVault"]
        try assertRefused(.invalidNames(.invalidCellName), slashName)
        var directoryName = good
        directoryName["names"] = ["group": "groups", "vault": "TheVault"]
        try assertRefused(.invalidNames(.reservedCellName), directoryName)

        for name in ["", "   ", " padded ", "line\nbreak", "bidi\u{202E}override", String(repeating: "n", count: 121)] {
            var bad = good
            bad["displayName"] = name
            try assertRefused(.invalidDisplayName, bad)
        }
        for type in ["", "Two Words", "tab\ttab", String(repeating: "t", count: 129)] {
            var bad = good
            bad["credentialType"] = type
            try assertRefused(.invalidCredentialType, bad)
        }
        // An IANA name as the database writes it, or UTC. An abbreviation or
        // an offset is not a name every runtime reads the same way.
        for zone in ["", "Europe/Atlantis", "PST", "CET", "GMT", "GMT+0100", "utc", "europe/oslo", "Europe/", "/Oslo",
                     "Europe/Oslo ", "Europe//Oslo", "Europe/Os lo", "Európe/Oslo", "1/2",
                     "America/Argentina/Buenos_Aires/Centro", "A/" + String(repeating: "b", count: 63)] {
            var bad = good
            bad["timeZoneID"] = zone
            try assertRefused(.invalidTimeZone, bad)
        }
        for prefix in ["", "purpose://", "candidate.group.", "purpose://with space.", "https://example.org/"] {
            var bad = good
            bad["purposePrefix"] = prefix
            try assertRefused(.invalidPurposePrefix, bad)
        }

        // Catalogue: a mode the format has, ids used once, labels that show.
        for catalogue: [String: Any] in [
            ["mode": "anything"],
            ["mode": "closed"],
            ["mode": "open", "roles": [[String: Any]]()],
            ["mode": "closed", "roles": [["id": TestRole.student, "labels": ["en": "A"]], ["id": TestRole.student, "labels": ["en": "B"]]]],
            ["mode": "closed", "roles": [["id": "", "labels": ["en": "A"]]]],
            ["mode": "closed", "roles": [["id": " student", "labels": ["en": "A"]]]],
            ["mode": "closed", "roles": [["id": TestRole.student, "labels": ["en": " "]]]],
            ["mode": "closed", "roles": [["id": TestRole.student, "labels": [String: String]()]]],
            ["mode": "closed", "roles": [["id": TestRole.student, "labels": ["e": "A"]]]],
        ] {
            var bad = good
            bad["initialRoles"] = catalogue
            try assertRefused(.invalidRoleCatalogue, bad)
        }
        // One label for a whole role is the format before iteration 6.
        var oneLabel = good
        oneLabel["initialRoles"] = ["mode": "closed", "roles": [["id": TestRole.student, "label": "A"]]] as [String: Any]
        try assertRefused(.unknownKey("initialRoles.roles.label"), oneLabel)
        // Labels are unique per language; the same word in two languages is fine.
        var sameLabel = good
        sameLabel["initialRoles"] = ["mode": "closed", "roles": [
            ["id": TestRole.student, "labels": ["nb-NO": "Student"]],
            ["id": TestRole.researcher, "labels": ["nb-NO": "student"]],
        ]] as [String: Any]
        try assertRefused(.duplicateRoleLabel, sameLabel)
        sameLabel["initialRoles"] = ["mode": "closed", "roles": [
            ["id": TestRole.student, "labels": ["nb-NO": "Student"]],
            ["id": TestRole.researcher, "labels": ["en-US": "Student"]],
        ]] as [String: Any]
        // Shown through the fallback order, both read "Student" in either
        // language: uniqueness is on what is shown, not on the raw key.
        try assertRefused(.duplicateRoleLabel, sameLabel)
        // The group's language is a language tag, or left out.
        for locale in ["", "norsk", "nb_NO", " nb-NO", "nb-NO-", "\u{00E6}\u{00F8}"] {
            var bad = good
            bad["locale"] = locale
            try assertRefused(.invalidLocale, bad)
        }
        var emptyClosed = good
        emptyClosed["initialRoles"] = ["mode": "closed", "roles": [[String: Any]]()] as [String: Any]
        XCTAssertEqual(try GroupDefinition.decode(try jsonData(emptyClosed)).initialRoles, .closed([]))

        // Sentences: only codes the cells have, only placeholders the code has.
        var unknownCode = good
        unknownCode["messages"] = ["key.note.hardware": "x"]
        try assertRefused(.invalidMessages(.unknownCode), unknownCode)
        var unknownPlaceholder = good
        unknownPlaceholder["messages"] = ["owner.since": "owner since {when}"]
        try assertRefused(.invalidMessages(.unknownPlaceholder(.ownerSince)), unknownPlaceholder)
        var silencedKeyNote = good
        silencedKeyNote["messages"] = ["key.note.software": " "]
        try assertRefused(.invalidMessages(.emptySentence(.keyNoteSoftware)), silencedKeyNote)
        silencedKeyNote["messages"] = ["key.note.software": "."]
        try assertRefused(.invalidMessages(.sentenceTooShort(.keyNoteSoftware)), silencedKeyNote)
        var vaguePreview = good
        vaguePreview["messages"] = ["new-role.preview": "Confirm routine renewal."]
        try assertRefused(.invalidMessages(.missingPlaceholder(.newRolePreview)), vaguePreview)

        // Keys: a descriptor that names nothing is refused where it stands.
        var emptyKey = descriptorJSON(definition.custodianKey)
        emptyKey["publicKey"] = ""
        var withEmptyKey = good
        withEmptyKey["custodianKey"] = emptyKey
        try assertRefused(.invalidKeyDescriptor(field: "custodianKey"), withEmptyKey)
        var emptyUUID = descriptorJSON(definition.founders[0])
        emptyUUID["uuid"] = ""
        var withEmptyUUID = good
        withEmptyUUID["founders"] = [emptyUUID]
        try assertRefused(.invalidKeyDescriptor(field: "founders"), withEmptyUUID)

        // A template the founders can never meet is refused at start, not at
        // genesis.
        var unmet = good
        unmet["ownershipTemplateID"] = OwnershipAgreement.allTwo.templateID
        try assertRefused(.ownershipTemplateUnmet, unmet)

        // Leaving the names out gives the derived ones.
        var derived = good
        derived["names"] = nil
        let names = try GroupDefinition.decode(try jsonData(derived)).names
        XCTAssertEqual(names.group, "Group-ifi-informasjonssystemer")
        XCTAssertEqual(names.vault, "GroupVault-ifi-informasjonssystemer")
    }

    // MARK: One owner = one key

    /// Every limit is a number of Unicode scalars. Counted as a reader counts
    /// characters, a letter with a million combining marks is one.
    func testLengthLimitsCountCodePointsNotCharacters() async throws {
        let definition = try makeDefinition(try await makeParties())
        let mark = "\u{0301}"
        func marked(_ base: String, scalars: Int) -> String {
            base + String(repeating: mark, count: scalars - base.unicodeScalars.count)
        }
        XCTAssertEqual(marked("A", scalars: 121).count, 1, "one character to a reader")
        XCTAssertEqual(marked("A", scalars: 121).unicodeScalars.count, 121)

        func verdict(_ change: (inout GroupDefinition.Draft) -> Void) -> GroupDefinitionError? {
            var draft = definition.draft
            change(&draft)
            do {
                _ = try GroupDefinition(validating: draft)
                return nil
            } catch {
                return error as? GroupDefinitionError
            }
        }
        XCTAssertNil(verdict { $0.displayName = marked("A", scalars: GroupDefinition.maximumDisplayNameLength) })
        XCTAssertEqual(verdict { $0.displayName = marked("A", scalars: GroupDefinition.maximumDisplayNameLength + 1) }, .invalidDisplayName)
        XCTAssertEqual(verdict { $0.displayName = marked("A", scalars: 2_000_000) }, .invalidDisplayName)

        XCTAssertNil(verdict { $0.credentialType = marked("T", scalars: GroupDefinition.maximumCredentialTypeLength) })
        XCTAssertEqual(verdict { $0.credentialType = marked("T", scalars: GroupDefinition.maximumCredentialTypeLength + 1) }, .invalidCredentialType)

        let prefix = GroupDefinition.purposeScheme + "p"
        XCTAssertNil(verdict { $0.purposePrefix = marked(prefix, scalars: GroupDefinition.maximumPurposePrefixLength) })
        XCTAssertEqual(verdict { $0.purposePrefix = marked(prefix, scalars: GroupDefinition.maximumPurposePrefixLength + 1) }, .invalidPurposePrefix)

        XCTAssertNil(verdict { $0.custodianKey.uuid = marked("u", scalars: GroupDefinition.maximumKeyUUIDLength) })
        XCTAssertEqual(
            verdict { $0.custodianKey.uuid = marked("u", scalars: GroupDefinition.maximumKeyUUIDLength + 1) },
            .invalidKeyDescriptor(field: "custodianKey"))
        XCTAssertEqual(
            verdict { $0.founders[0].uuid = marked("u", scalars: GroupDefinition.maximumKeyUUIDLength + 1) },
            .invalidKeyDescriptor(field: "founders"))

        // Roles: the id is a `GroupIdentifier`, exactly its length in ASCII;
        // the label in a closed catalogue is bounded in scalars.
        XCTAssertEqual(GroupRoleCatalogue.maximumIDLength, GroupIdentifier.length)
        XCTAssertTrue(GroupRoleCatalogue.open.allows(String(repeating: "a", count: GroupIdentifier.length)))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(String(repeating: "a", count: GroupIdentifier.length - 1)))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(String(repeating: "a", count: GroupIdentifier.length + 1)))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(marked("a", scalars: GroupIdentifier.length)))
        XCTAssertFalse(GroupRoleCatalogue.open.allows(marked("a", scalars: 100_000)))
        XCTAssertNil(verdict { $0.initialRoles = .closed([GroupRole(id: TestRole.student, labels: ["en-US": marked("L", scalars: GroupRoleCatalogue.maximumLabelLength)])]) })
        XCTAssertEqual(
            verdict { $0.initialRoles = .closed([GroupRole(id: TestRole.student, labels: ["en-US": marked("L", scalars: GroupRoleCatalogue.maximumLabelLength + 1)])]) },
            .invalidRoleCatalogue)
        XCTAssertEqual(
            verdict { $0.initialRoles = .closed([GroupRole(id: marked("a", scalars: GroupRoleCatalogue.maximumIDLength + 1), labels: ["en-US": "L"])]) },
            .invalidRoleCatalogue)
        XCTAssertEqual(verdict { $0.ownerRoleID = "owner" }, .invalidOwnerRoleID)
        XCTAssertEqual(verdict { $0.ownerRoleID = marked("a", scalars: GroupIdentifier.length) }, .invalidOwnerRoleID)

        // What is accepted is bounded in bytes: four per scalar at most.
        let longest = try GroupDefinition(validating: {
            var draft = definition.draft
            draft.displayName = String(repeating: "\u{1F600}", count: GroupDefinition.maximumDisplayNameLength)
            return draft
        }())
        XCTAssertEqual(longest.displayName.utf8.count, 4 * GroupDefinition.maximumDisplayNameLength)
    }

    /// The verdict on a text does not depend on which Unicode version the
    /// runtime carries, and nothing that shows as nothing is let through.
    func testTextThatShowsNothingOrIsTooNewIsRefused() async throws {
        let definition = try makeDefinition(try await makeParties())
        func verdict(_ name: String) -> GroupDefinitionError? {
            var draft = definition.draft
            draft.displayName = name
            do {
                _ = try GroupDefinition(validating: draft)
                return nil
            } catch {
                return error as? GroupDefinitionError
            }
        }
        // Blank characters that are neither white space nor "format".
        for blank in ["\u{3164}", "\u{FFA0}", "\u{115F}", "\u{1160}", "\u{2800}", "\u{034F}", "\u{00AD}", "\u{180B}", "\u{FE00}"] {
            XCTAssertEqual(verdict("Styret" + blank), .invalidDisplayName, blank.debugDescription)
            XCTAssertEqual(verdict("Sty" + blank + "ret"), .invalidDisplayName, blank.debugDescription)
            XCTAssertEqual(verdict(blank), .invalidDisplayName, blank.debugDescription)
            XCTAssertFalse(GroupRoleCatalogue.open.allows("role" + blank), blank.debugDescription)
        }
        // Assigned in Unicode 16: refused by a runtime that knows it and by
        // one that does not. Assigned in 15.0: accepted by both.
        XCTAssertEqual(verdict("Group \u{1FADC}"), .invalidDisplayName)
        XCTAssertEqual(verdict("Group \u{1C89}"), .invalidDisplayName)
        XCTAssertEqual(verdict("Group \u{0378}"), .invalidDisplayName, "never assigned")
        XCTAssertEqual(verdict("Group \u{E000}"), .invalidDisplayName, "private use")
        XCTAssertNil(verdict("Group \u{1FAE8}"))
        XCTAssertFalse(GroupRoleCatalogue.open.allows("role-\u{1FADC}"))
        // A role id is ASCII: a character every runtime knows is refused too.
        XCTAssertFalse(GroupRoleCatalogue.open.allows("role-\u{1FAE8}"))
        XCTAssertFalse(GroupRoleCatalogue.open.allows("r\u{00F8}lle-abcdef"))

        // A joiner inside a word is how some scripts are written. In a name
        // and a label it is let through; in an identifier it is not.
        let persian = "\u{0645}\u{06CC}\u{200C}\u{062F}\u{0647}\u{062F}"
        XCTAssertNil(verdict(persian))
        XCTAssertNil(verdict("I \u{2764}\u{FE0F} groups"))
        XCTAssertNil(verdict("\u{1F441}\u{FE0F}\u{200D}\u{1F5E8}\u{FE0F} Watch"))
        for misplaced in ["\u{200C}Styret", "Styret \u{200D}gruppe", "Sty\u{200C}\u{200C}ret", "\u{FE0F}", "\u{200D}"] {
            XCTAssertEqual(verdict(misplaced), .invalidDisplayName, misplaced.debugDescription)
        }
        XCTAssertFalse(GroupRoleCatalogue.open.allows("stu\u{200C}dent"))
        XCTAssertNoThrow(try GroupRoleCatalogue.closed([GroupRole(id: TestRole.student, labels: ["en-US": persian])]).validate())
        XCTAssertThrowsError(try GroupRoleCatalogue.closed([GroupRole(id: "t6g1b8\u{200D}z5r2n", labels: ["en-US": "A"])]).validate())
        XCTAssertThrowsError(try GroupRoleCatalogue.closed([GroupRole(id: TestRole.student, labels: ["en-US": "A\u{3164}"])]).validate())
        var withJoinerInType = definition.draft
        withJoinerInType.credentialType = "Role\u{200D}Credential"
        assertRefused(.invalidCredentialType, withJoinerInType)
    }

    /// JSON null is never read as "left out": the same bytes are refused as a
    /// file and as a record, at every level.
    func testNullIsNotAbsent() async throws {
        let pinned = try makeDefinition(try await makeParties())
        let good = definitionJSON(pinned)
        XCTAssertNoThrow(try GroupDefinition.decode(try jsonData(good)))

        for key in ["genesisOpenUntil", "names", "messages", "displayName", "founders", "initialRoles"] {
            var bad = good
            bad[key] = NSNull()
            try assertRefused(.nullValue, bad)
        }
        var openWithNullRoles = good
        openWithNullRoles["initialRoles"] = ["mode": "open", "roles": NSNull()] as [String: Any]
        try assertRefused(.nullValue, openWithNullRoles)
        var nullInFounder = descriptorJSON(pinned.founders[0])
        nullInFounder["displayName"] = NSNull()
        var withNullInFounder = good
        withNullInFounder["founders"] = [nullInFounder]
        try assertRefused(.nullValue, withNullInFounder)
        var nullSentence = good
        nullSentence["messages"] = ["requires.all": NSNull()]
        try assertRefused(.nullValue, nullSentence)
        XCTAssertEqual(GroupDefinitionError.nullValue.reasonCode, "null_value")

        // A record: the same verdict as the file, not another one.
        var recorded = try XCTUnwrap(JSONSerialization.jsonObject(
            with: try pinned.with(trust: .nodeLedger).canonicalFileData()) as? [String: Any])
        XCTAssertNoThrow(try GroupDefinition.decodeRecorded(try jsonData(recorded)))
        recorded["genesisOpenUntil"] = NSNull()
        let decoders: [(Data) throws -> GroupDefinition] = [
            { try GroupDefinition.decode($0) }, { try GroupDefinition.decodeRecorded($0) },
        ]
        for decode in decoders {
            XCTAssertThrowsError(try decode(try jsonData(recorded))) { error in
                XCTAssertEqual(error as? GroupDefinitionError, .nullValue)
            }
        }
        // And the catalogue on its own says the same about the same object.
        XCTAssertThrowsError(try JSONDecoder().decode(GroupRoleCatalogue.self, from: Data("{\"mode\":\"open\",\"roles\":null}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(GroupRoleCatalogue.self, from: Data("{\"mode\":\"closed\",\"roles\":null}".utf8)))
        XCTAssertThrowsError(try JSONDecoder().decode(GroupMessageTable.self, from: Data("{\"requires.all\":null}".utf8)))
    }

    func testDuplicateFoundersAreRefused() async throws {
        let parties = try await makeParties(founderNames: ["kjetil", "petter"])
        let definition = try makeDefinition(parties)
        let kjetil = definition.founders[0]
        let petter = definition.founders[1]

        // The same founder twice.
        var twice = definitionJSON(definition)
        twice["founders"] = [descriptorJSON(kjetil), descriptorJSON(kjetil)]
        try assertRefused(.duplicateFounder(kjetil.uuid), twice)

        // The same uuid under another key.
        var sameUUID = petter
        sameUUID.uuid = kjetil.uuid
        var uuidTwice = definitionJSON(definition)
        uuidTwice["founders"] = [descriptorJSON(kjetil), descriptorJSON(sameUUID)]
        try assertRefused(.duplicateFounder(kjetil.uuid), uuidTwice)

        // Two people with the same key bytes: one key would count as two owners.
        var sameKey = petter
        sameKey.publicKey = kjetil.publicKey
        var keyTwice = definitionJSON(definition)
        keyTwice["founders"] = [descriptorJSON(kjetil), descriptorJSON(sameKey)]
        try assertRefused(.duplicateFounderKey(petter.uuid), keyTwice)

        // Built in memory, the same rule holds.
        var inMemory = definition.draft
        inMemory.founders = [kjetil, sameKey]
        assertRefused(.duplicateFounderKey(petter.uuid), inMemory)

        var tooMany = definition.draft
        tooMany.founders = (0...GroupDefinition.maximumFounders).map {
            IdentityPublicKeyDescriptor(
                uuid: "founder-\($0)", publicKey: Data("key-\($0)".utf8), algorithm: .EdDSA, curveType: .Curve25519)
        }
        assertRefused(.tooManyFounders, tooMany)
    }

    func testCustodianAsCellOwnerOrFounderIsRefused() async throws {
        let parties = try await makeParties()
        let definition = try makeDefinition(parties)

        var same = definitionJSON(definition)
        same["cellOwnerKey"] = descriptorJSON(definition.custodianKey)
        try assertRefused(.custodianIsCellOwner, same)

        // Another name on the same key is still the same key.
        var renamed = definition.custodianKey
        renamed.uuid = UUID().uuidString
        renamed.displayName = "cell owner"
        var sameKey = definitionJSON(definition)
        sameKey["cellOwnerKey"] = descriptorJSON(renamed)
        try assertRefused(.custodianIsCellOwner, sameKey)

        // And another key under the same uuid is still the same identity.
        var rekeyed = definition.cellOwnerKey
        rekeyed.uuid = definition.custodianKey.uuid
        var sameUUID = definitionJSON(definition)
        sameUUID["cellOwnerKey"] = descriptorJSON(rekeyed)
        try assertRefused(.custodianIsCellOwner, sameUUID)

        // The group key is never a requester, so it cannot be a founder.
        var custodianFounds = definitionJSON(definition)
        custodianFounds["founders"] = [descriptorJSON(definition.custodianKey)]
        try assertRefused(.founderIsGroupIdentity(definition.custodianKey.uuid), custodianFounds)

        var ownerFounds = definitionJSON(definition)
        ownerFounds["founders"] = [descriptorJSON(definition.founders[0]), descriptorJSON(definition.cellOwnerKey)]
        try assertRefused(.founderIsGroupIdentity(definition.cellOwnerKey.uuid), ownerFounds)
    }

    // MARK: Genesis window

    func testGenesisIsClosedUnlessTheFileOpensADatedWindow() async throws {
        let parties = try await makeParties()
        let closed = try makeDefinition(parties, genesisOpenUntil: nil)
        XCTAssertFalse(closed.genesisIsOpen(now: FixtureGroup.duringGenesis))
        XCTAssertFalse(closed.genesisIsOpen(now: .distantPast))
        XCTAssertEqual(closed.trust, .pinned(genesisOpenUntil: nil))

        let open = try makeDefinition(parties)
        XCTAssertTrue(open.genesisIsOpen(now: FixtureGroup.duringGenesis))
        XCTAssertFalse(open.genesisIsOpen(now: FixtureGroup.afterGenesis))
        let until = try XCTUnwrap(ISO8601DateFormatter().date(from: FixtureGroup.genesisOpenUntil))
        XCTAssertFalse(open.genesisIsOpen(now: until), "the window closes at the stated time")
        XCTAssertTrue(open.genesisIsOpen(now: until.addingTimeInterval(-1)))

        // A group the node ledger anchors is never opened by its definition.
        let ledger = try open.with(trust: .nodeLedger)
        XCTAssertFalse(ledger.genesisIsOpen(now: FixtureGroup.duringGenesis))
        XCTAssertFalse(ledger.genesisIsOpen(now: .distantPast))
    }

    // MARK: A group is data

    func testTheFixtureFileIsAWholeGroup() throws {
        let data = try Data(contentsOf: FixtureGroup.fixtureURL("group-definition.informasjonssystemer.json"))
        let definition = try GroupDefinition.decode(data)

        // Its cells and identity contexts are the ones the approved surface
        // and the provisioned identities already use.
        XCTAssertEqual(definition.anchor.id, FixtureGroup.anchorID)
        XCTAssertEqual(definition.names.group, FixtureGroup.cellName)
        XCTAssertEqual(definition.names.vault, FixtureGroup.vaultCellName)
        XCTAssertEqual(definition.names.groupEndpoint, FixtureGroup.endpoint)
        XCTAssertEqual(definition.names.vaultEndpoint, FixtureGroup.vaultEndpoint)
        XCTAssertEqual(definition.anchor.ownerContext, FixtureGroup.identityContext)
        XCTAssertEqual(definition.anchor.custodianContext, FixtureGroup.custodianContext)
        XCTAssertEqual(definition.initialRoles, FixtureGroup.roles)
        XCTAssertEqual(definition.timeZoneID, "Europe/Oslo")
        XCTAssertEqual(definition.locale, "nb-NO")
        XCTAssertEqual(definition.displayLocale, "nb-NO")
        XCTAssertEqual(definition.purposePrefix, FixtureGroup.purposePrefix)
        XCTAssertEqual(definition.keyCustody, .softwareTestKeyAllowed)
        XCTAssertEqual(definition.trust, .pinned(genesisOpenUntil: FixtureGroup.genesisOpenUntil))
        XCTAssertEqual(definition.founders.count, 1)
        XCTAssertEqual(try definition.expectedSealHash().count, 32)

        // It words every sentence itself, and the wording is the group's own.
        XCTAssertEqual(Set(definition.messages.sentences.keys), Set(GroupMessageCode.allCases))
        XCTAssertEqual(
            definition.messages.sentence(.keyNoteSoftware),
            "Testnøkkel på staging: gruppenøkkelen ligger i programvare i hvelvet til KMS finnes."
        )
        XCTAssertEqual(
            definition.messages.sentence(.newRolePreviewCohort, [
                "group": definition.displayName, "who": "Ada", "role": "student", "cohort": "H2026", "date": "30.06.2027",
            ]),
            // The approved v2 preview names the group by its short name.
            "Informasjonssystemer bekrefter at Ada har rollen «student» i kullet H2026, gyldig til 30.06.2027. Beviset kan trekkes tilbake."
        )

        // Every sentence the approved surface shows comes out of the table
        // as the surface has it: nothing is left for a cell to word.
        let said = definition.messages
        let approved: [(String, String)] = [
            (said.sentence(.requiresOne), "én eier"),
            (said.sentence(.requiresTwo), "to eiere"),
            (said.sentence(.requiresThree), "tre eiere"),
            (said.sentence(.requiresCount, ["count": "4"]), "4 eiere"),
            (said.sentence(.requiresAll), "alle eiere"),
            (said.sentence(.requiresAllOnlyYou), "alle eiere, det er bare deg nå"),
            (said.sentence(.requiresUnknown), "ukjent"),
            (said.sentence(.policyLabel, ["version": "1", "date": "01.12.2026"]), "Policy v1 · siden 01.12.2026"),
            (said.sentence(.ownerSince, ["date": "01.12"]), "eier siden 01.12"),
            (said.sentence(.roleValidUntil, ["date": "30.06.2027"]), "gyldig til 30.06.2027"),
            (said.sentence(.roleGivenBy, ["names": ["kjetil", "petter"].joined(separator: said.sentence(.nameSeparator))]), "gitt av kjetil, petter"),
            (said.sentence(.identityShort, ["suffix": "A11C"]), "identitet …A11C"),
            (said.sentence(.holderUnknown), "ukjent"),
            (said.sentence(.roleStatusActive), "aktiv"),
            (said.sentence(.roleStatusRevoked), "trukket"),
            (said.sentence(.roleStatusRevokedOn, ["date": "19.11"]), "trukket 19.11"),
            (said.sentence(.roleRevokedBy, ["names": "Petter"]), "trukket av Petter"),
            (said.sentence(.rolesCountMany, ["count": "0"]), "0 aktive"),
            (said.sentence(.rolesCountOne), "1 aktiv"),
            (said.sentence(.rolesCountMany, ["count": "2"]), "2 aktive"),
            (said.sentence(.rolesCountWithRevoked, ["active": said.sentence(.rolesCountOne), "count": "3"]), "1 aktiv, 3 trukket"),
            (["H2026", "gyldig til 30.06.2027"].joined(separator: said.sentence(.detailSeparator)), "H2026 · gyldig til 30.06.2027"),
            (said.sentence(.proposalTitleRoleIssue), "Gi rolle"),
            (said.sentence(.proposalTitleRoleRevoke), "Trekk rolle"),
            (said.sentence(.proposalTitlePolicyAmend), "Endre policy"),
            (said.sentence(.proposalTitlePolicyAmendVersion, ["version": "2"]), "Endre policy (v2)"),
            (said.sentence(.proposalTitleOwnerAdd, ["names": "Petter Nielsen", "version": "2"]),
             "Legg til Petter Nielsen som eier (policy v2)"),
            (said.sentence(.proposalExpires, ["date": "08.12.2026"]), "Utløper 08.12.2026."),
            (said.sentence(.proposalRule, ["rule": "Gi eller trekke rolle", "requires": "én eier", "approved": "1"]), "Krever én eier. 1 har godkjent."),
            (said.sentence(.proposalRuleNoneApproved, ["rule": "Endre policy eller eiere", "requires": said.sentence(.requiresAllOnlyYou)]),
             "Krever alle eiere, det er bare deg nå. Ingen har godkjent ennå."),
            (said.sentence(.journalCreated, ["summary": "S"]), "Forslag: S"),
            (said.sentence(.journalApproved, ["actor": "kjetil", "summary": "S"]), "Godkjent av kjetil: S"),
            (said.sentence(.journalRejected, ["actor": "kjetil", "summary": "S"]), "Avvist av kjetil: S"),
            (said.sentence(.journalExpired, ["summary": "S"]), "Utløpt: S"),
            (said.sentence(.journalFailed, ["summary": "S"]), "Ikke signert: S"),
            (said.sentence(.journalGenesisOneOwner, ["version": "1", "name": "Kjetil"]),
             "Gruppa opprettet med policy v1 (Kjetil eneste eier)"),
            (said.sentence(.journalRoleIssued, ["role": "Forsker", "holder": "Sara Nilsen", "names": "Kjetil"]),
             "Rollen «Forsker» gitt til Sara Nilsen, godkjent av Kjetil"),
            (said.sentence(.journalRoleRevoked, ["role": "Student", "holder": "Testkonto 3", "names": "Petter"]),
             "Rollen «Student» trukket for Testkonto 3, godkjent av Petter"),
            (said.sentence(.recipientNotFound), "Fant ingen mottaker for denne referansen."),
            (said.sentence(.recipientResolved, ["label": "Ada", "suffix": "A11C"]), "Ada (identitet …A11C)"),
            (said.sentence(.recipientResolvedAccepted, ["label": "Ola Student", "suffix": "19ae"]),
             "Ola Student (identitet …19ae), har akseptert invitasjonen"),
            (said.sentence(.newRolePreview, ["group": "G", "who": "Ada", "role": "student", "date": "30.06.2027"]),
             "Informasjonssystemer bekrefter at Ada har rollen «student», gyldig til 30.06.2027. Beviset kan trekkes tilbake."),
            (said.sentence(.newRoleRule, ["rule": "Gi eller trekke rolle", "requires": "én eier"]),
             "Gi eller trekke rolle: én eier er nok. Du godkjenner med passkey, og hvelvet signerer."),
            (said.sentence(.dateFormat), "dd.MM.yyyy"),
            (said.sentence(.dayMonthFormat), "dd.MM"),
            (said.sentence(.dayMonthTimeFormat), "dd.MM HH:mm"),
        ]
        for (rendered, expected) in approved {
            XCTAssertEqual(rendered, expected)
        }
        // The journal's time pattern gives what the approved state shows.
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: definition.timeZoneID)
        formatter.dateFormat = said.sentence(.dayMonthTimeFormat)
        XCTAssertEqual(formatter.string(from: try XCTUnwrap(ISO8601DateFormatter().date(from: definition.sealedAt))), "01.12 01:00")

        // The canonical bytes are one form of the same definition, whatever
        // order and spacing the file had.
        let canonical = try definition.canonicalFileData()
        XCTAssertEqual(try GroupDefinition.decode(canonical), definition)
        XCTAssertEqual(try GroupDefinition.decode(canonical).canonicalFileData(), canonical)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let reordered = try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted])
        XCTAssertNotEqual(reordered, data)
        XCTAssertEqual(try GroupDefinition.decode(reordered).canonicalFileData(), canonical)
        XCTAssertFalse(String(decoding: canonical, as: UTF8.self).contains("\n"))
    }

    /// The hard requirement behind "a group is data": no product or group is
    /// named by the group entity's sources.
    func testNoGroupIsNamedInTheSources() throws {
        let directory = FixtureGroup.packageRoot()
            .appendingPathComponent("Sources/CellBase/Organization/GroupEntity", isDirectory: true)
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        XCTAssertGreaterThanOrEqual(files.count, 6, "looked in \(directory.path)")
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8).lowercased()
            for name in ["informasjonssystemer", "palazzo", "dimy", "ifi-", "uio", "staging"] {
                XCTAssertFalse(text.contains(name), "\(file.lastPathComponent) names \(name)")
            }
            XCTAssertTrue(text.hasPrefix("// spdx-license-identifier: apache-2.0\n"), file.lastPathComponent)
        }
    }

    // MARK: Hash and canonical form

    func testDefinitionHashCoversWhatMakesTheGroupAndNothingElse() async throws {
        let parties = try await makeParties(founderNames: ["kjetil", "petter"])
        let definition = try makeDefinition(parties)
        let expected = try definition.definitionHash()
        XCTAssertEqual(expected.count, 32)
        XCTAssertEqual(try makeDefinition(parties).definitionHash(), expected)
        XCTAssertNotEqual(expected, try definition.expectedSealHash())

        func hash(_ change: (inout GroupDefinition.Draft) throws -> Void) throws -> Data {
            var draft = definition.draft
            try change(&draft)
            return try GroupDefinition(validating: draft).definitionHash()
        }

        // Left out: what the owners or the node may change without the group
        // becoming another group.
        XCTAssertEqual(try hash { $0.initialRoles = .open }, expected)
        XCTAssertEqual(try hash {
            $0.messages = try GroupMessageTable(validating: ["requires.all": "everyone"])
        }, expected)
        XCTAssertEqual(try hash { $0.trust = .nodeLedger }, expected)
        XCTAssertEqual(try hash { $0.trust = .pinned(genesisOpenUntil: nil) }, expected)

        // Everything else is in it.
        let other = try descriptor(try await identity("someone else"))
        let another = try descriptor(try await identity("someone else again"))
        let changes: [(String, (inout GroupDefinition.Draft) throws -> Void)] = [
            ("anchor", { $0.anchor = try GroupAnchor(validating: "entity:another-group") }),
            ("names", { $0.names = try GroupNames(validatingGroup: "OtherGroup", vault: "OtherVault") }),
            ("displayName", { $0.displayName = "Another name" }),
            ("credentialType", { $0.credentialType = "OtherCredential" }),
            ("template", { $0.ownershipTemplateID = OwnershipAgreement.allTwo.templateID }),
            ("ownerRoleID", { $0.ownerRoleID = TestRole.moderator.rawValue }),
            ("sealedAt", { $0.sealedAt = "2026-12-02T00:00:00Z" }),
            ("timeZone", { $0.timeZoneID = "UTC" }),
            ("purposePrefix", { $0.purposePrefix = "purpose://other." }),
            ("founders", { $0.founders = [$0.founders[0]] }),
            ("founder order", { $0.founders = $0.founders.reversed() }),
            ("custodian", { $0.custodianKey = other }),
            ("cellOwner", { $0.cellOwnerKey = another }),
            ("keyCustody", { $0.keyCustody = .nonExportableRequired }),
        ]
        var seen: Set<Data> = [expected]
        for (name, change) in changes {
            let changed = try hash(change)
            XCTAssertTrue(seen.insert(changed).inserted, "\(name) must change the definition hash")
        }
    }

    func testARecordedDefinitionCarriesNoGenesisWindow() async throws {
        let parties = try await makeParties()
        let pinned = try makeDefinition(parties)
        let recorded = try pinned.with(trust: .nodeLedger)
        XCTAssertNotEqual(recorded, pinned)

        // The recorded bytes have no window, and read back as a ledger group.
        let bytes = try recorded.canonicalFileData()
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        XCTAssertNil(object["genesisOpenUntil"])
        XCTAssertEqual(try GroupDefinition.decodeRecorded(bytes), recorded)
        XCTAssertEqual(try GroupDefinition.decodeRecorded(bytes).trust, .nodeLedger)
        XCTAssertEqual(try GroupDefinition.decodeRecorded(bytes).definitionHash(), try pinned.definitionHash())

        // A record cannot open genesis for itself.
        XCTAssertThrowsError(try GroupDefinition.decodeRecorded(try pinned.canonicalFileData())) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .genesisWindowNotAllowed)
        }
        // The same checks as a file otherwise.
        var withOperator = object
        withOperator["operatorKey"] = descriptorJSON(pinned.cellOwnerKey)
        XCTAssertThrowsError(try GroupDefinition.decodeRecorded(try jsonData(withOperator))) { error in
            XCTAssertEqual(error as? GroupDefinitionError, .unknownKey("operatorKey"))
        }
        // The same bytes as a start-time file pin the group, closed.
        XCTAssertEqual(try GroupDefinition.decode(bytes).trust, .pinned(genesisOpenUntil: nil))
    }

    // MARK: Many groups

    func testTwoDefinitionsMayNotShareAnchorNameKeyOrDisplayName() async throws {
        let first = try makeDefinition(try await makeParties())
        let second = try await makeOtherDefinition()
        XCTAssertNil(first.conflict(with: second))
        XCTAssertNil(second.conflict(with: first))
        XCTAssertNil(GroupDefinition.firstConflict(in: [first, second]))
        XCTAssertNil(GroupDefinition.firstConflict(in: []))

        func other(_ change: (inout GroupDefinition.Draft) throws -> Void) throws -> GroupDefinition {
            var draft = second.draft
            try change(&draft)
            return try GroupDefinition(validating: draft)
        }

        let sameAnchor = try other { $0.anchor = first.anchor; $0.names = second.names }
        XCTAssertEqual(first.conflict(with: sameAnchor), .anchor)
        XCTAssertEqual(first.conflict(with: first), .anchor)

        // One group's vault name as the other's group name, in another case.
        let sameName = try other {
            $0.names = try GroupNames(validatingGroup: FixtureGroup.vaultCellName.uppercased(), vault: "SomethingElse")
        }
        XCTAssertEqual(first.conflict(with: sameName), .cellName)
        XCTAssertEqual(sameName.conflict(with: first), .cellName)

        // One group's custodian key as the other's cell owner key.
        let sameKey = try other { $0.cellOwnerKey = first.custodianKey }
        XCTAssertEqual(first.conflict(with: sameKey), .groupKey)
        var renamed = first.cellOwnerKey
        renamed.uuid = "another-uuid"
        XCTAssertEqual(first.conflict(with: try other { $0.custodianKey = renamed }), .groupKey, "same key bytes under another uuid")

        // A founder of one group may not be the other's cell owner.
        let founderIsOwner = try other { $0.founders = [first.cellOwnerKey] }
        XCTAssertEqual(first.conflict(with: founderIsOwner), .founderIsGroupIdentity)
        XCTAssertEqual(founderIsOwner.conflict(with: first), .founderIsGroupIdentity)
        // The same person may found both.
        XCTAssertNil(first.conflict(with: try other { $0.founders = first.founders }))

        // Names a reader takes for the same: case and width folded (spacing:
        // GroupNamingTests).
        let lookalike = try await makeOtherDefinition(
            slug: "third-group", displayName: "ＩＮＦＯＲＭＡＳＪＯＮＳｓｙｓｔｅｍｅｒ")
        XCTAssertEqual(first.conflict(with: lookalike), .displayName)
        XCTAssertEqual(GroupDefinitionConflict.displayName.rawValue, "display_name_taken")

        // Case is folded, not just lowered, and what does not show does not
        // make a name another name.
        let strasse = try await makeOtherDefinition(slug: "strasse-one", displayName: "Straße")
        let capitals = try await makeOtherDefinition(slug: "strasse-two", displayName: "STRASSE")
        XCTAssertEqual(strasse.conflict(with: capitals), .displayName)
        XCTAssertEqual(capitals.conflict(with: strasse), .displayName)
        let plain = try await makeOtherDefinition(slug: "styret-one", displayName: "Styret")
        let joined = try await makeOtherDefinition(slug: "styret-two", displayName: "Sty\u{200C}ret")
        XCTAssertNotEqual(plain.displayName, joined.displayName)
        XCTAssertEqual(plain.conflict(with: joined), .displayName)

        let found = try XCTUnwrap(GroupDefinition.firstConflict(in: [second, first, lookalike]))
        XCTAssertEqual(found.first, first.anchor)
        XCTAssertEqual(found.second, lookalike.anchor)
        XCTAssertEqual(found.conflict, .displayName)
        XCTAssertEqual(GroupDefinition.firstConflict(in: [first, second, first])?.conflict, .anchor)
    }

    func testIdentityContextsArePureAndInOrder() async throws {
        let first = try makeDefinition(try await makeParties())
        let second = try await makeOtherDefinition()
        let contexts = GroupDefinition.identityContexts(of: [first, second])
        XCTAssertEqual(contexts.map(\.context), [
            "entity:ifi-informasjonssystemer",
            "entity:ifi-informasjonssystemer:custodian",
            "entity:another-group",
            "entity:another-group:custodian",
        ])
        XCTAssertEqual(contexts.map(\.role), [.cellOwner, .custodian, .cellOwner, .custodian])
        XCTAssertEqual(contexts.map(\.key), [first.cellOwnerKey, first.custodianKey, second.cellOwnerKey, second.custodianKey])
        XCTAssertEqual(contexts.map(\.anchor), [first.anchor, first.anchor, second.anchor, second.anchor])
        XCTAssertEqual(GroupDefinition.identityContexts(of: []), [])
        // Founders are people, not group identities: no context is made for them.
        XCTAssertFalse(contexts.contains { context in first.founders.contains(context.key) })
        // No host, no vault: the same answer every time.
        XCTAssertEqual(GroupDefinition.identityContexts(of: [first, second]), contexts)
    }
}
