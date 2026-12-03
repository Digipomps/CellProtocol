// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  InteropFixturesV1GroupLedgerCases.swift
//
//  Golden cases for the node ledger of the group entity: the hash of each
//  kind of record, the bytes a node owner signs as the head, the verdict on
//  whole ledgers (valid, cut back, reordered, altered, forged, replaced,
//  malformed) and the verdict on a founder's receipt. Python and Go must
//  reach the same bytes and the same verdicts.
//
//  `canonicalBase64` and `canonicalSHA256Hex` by type:
//    GroupLedgerRecord            tag + canonical record; the SHA-256 is the record hash
//    GroupLedgerHead              tag + canonical head without its signature: the signed bytes
//    GroupLedgerVerdictInput      records, head, node key and known heads as sorted-key JSON
//    GroupReceiptVerdictInput     a receipt and the ledger it is held against, as sorted-key JSON
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
@testable import CellBase

extension InteropFixturesV1Tests {
    /// The node owner: the key that signs ledger heads. A public test key.
    static let groupNodeOwner = party("group-node-owner", uuid: "0D9A0000-0000-4000-8000-00000000A0DE")

    struct GroupLedgerVerdictInput: Codable {
        var records: [GroupLedgerRecord]
        var head: GroupLedgerHead
        var nodeKey: IdentityPublicKeyDescriptor
        var knownHeads: [GroupLedgerHead]
    }

    struct GroupReceiptVerdictInput: Codable {
        var receipt: GroupFoundingReceipt
        var records: [GroupLedgerRecord]
        var head: GroupLedgerHead
        var nodeKey: IdentityPublicKeyDescriptor
    }

    static let groupLedgerStart = rfc3339("2026-10-02T09:00:00Z")
    static let groupLedgerGroupCell = "5C0FFA1D-0000-4000-8000-000000000001"
    static let groupLedgerVaultCell = "5C0FFA1D-0000-4000-8000-000000000002"
    static let groupLedgerStopReason = "Nøkkelbytte pågår – stoppet av drift"

    static func groupLedgerNode(_ party: Party) -> GroupLedgerTestNode {
        GroupLedgerTestNode(key: party.key, name: party.name, uuid: party.uuid)
    }

    /// A second group for the ledger, with keys of its own.
    static func groupLedgerDefinition(_ slug: String, number: Int, displayName: String, founder: Party) throws -> GroupDefinition {
        let anchor = try GroupAnchor(slug: slug)
        return try GroupDefinition(validating: GroupDefinition.Draft(
            anchor: anchor,
            displayName: displayName,
            credentialType: "InteropLedgerRoleCredential",
            ownershipTemplateID: OwnershipAgreement.oneAlone.templateID,
            ownerRoleID: TestRole.owner.rawValue,
            sealedAt: groupSealedAt,
            timeZoneID: "UTC",
            initialRoles: .open,
            purposePrefix: "purpose://test.\(slug).",
            founders: [founder.descriptor],
            custodianKey: party("\(slug)-custodian", uuid: "0D9A0000-0000-4000-8000-0000000C0\(number)57").descriptor,
            cellOwnerKey: party("\(slug)-cell-owner", uuid: "0D9A0000-0000-4000-8000-0000000C0\(number)11").descriptor,
            keyCustody: .softwareTestKeyAllowed,
            trust: .nodeLedger
        ))
    }

    /// What the ledger contributes to `group.contract`.
    static func groupLedgerContractObject() -> [String: Any] {
        [
            "recordHashTag": GroupLedgerRecord.hashDomainSeparator,
            "headSigningTag": GroupLedgerHead.signingDomainSeparator,
            "originTag": GroupLedger.originDomainSeparator,
            "originHashBase64": GroupLedger.originHash.base64EncodedString(),
            "kinds": GroupLedgerRecord.Kind.allCases.map(\.rawValue),
            "kindsWithHashes": GroupLedgerRecord.Kind.allCases.filter(\.carriesHashes).map(\.rawValue),
            "verdicts": GroupLedgerVerdict.allCases.map(\.rawValue),
            "appendRefusals": GroupLedgerRefusal.allCases.map(\.rawValue),
            "receiptVerdicts": GroupReceiptVerdict.allCases.map(\.rawValue),
            "maximumReservationSeconds": Int(GroupLedgerRecord.maximumReservation),
            "maximumGenesisWindowSeconds": Int(GroupLedgerRecord.maximumGenesisWindow),
            "reasonLength": [GroupLedgerRecord.reasonLengths.lowerBound, GroupLedgerRecord.reasonLengths.upperBound],
            "maximumCellUUIDLength": GroupLedgerRecord.maximumCellUUIDLength,
        ]
    }

    static func groupLedgerCases(definition: GroupDefinition) throws -> [Case] {
        var cases: [Case] = []
        let node = groupLedgerNode(groupNodeOwner)
        let attacker = groupLedgerNode(mallory)
        let second = try groupLedgerDefinition("interop-second", number: 2, displayName: "Interop Second (test)", founder: bob)
        let third = try groupLedgerDefinition("interop-third-group", number: 3, displayName: "Interop Third (test)", founder: alice)
        func at(_ seconds: TimeInterval) -> Date { groupLedgerStart.addingTimeInterval(seconds) }

        let empty = try GroupLedgerForge.empty(node)
        var ledger = empty
        ledger = try GroupLedgerForge.appending(ledger, .genesisOpened(for: definition), node: node, now: at(0))
        ledger = try GroupLedgerForge.appending(ledger, .cells(
            of: definition, groupCellUUID: groupLedgerGroupCell, vaultCellUUID: groupLedgerVaultCell), node: node, now: at(60))
        ledger = try GroupLedgerForge.appending(ledger, .active(definition), node: node, now: at(120))
        let founded = ledger
        ledger = try GroupLedgerForge.appending(ledger, .declared(second), node: node, now: at(180))
        ledger = try GroupLedgerForge.appending(ledger, .stopped(definition.anchor, reason: groupLedgerStopReason), node: node, now: at(240))
        let stopped = ledger
        ledger = try GroupLedgerForge.appending(ledger, .resumed(definition.anchor), node: node, now: at(300))
        ledger = try GroupLedgerForge.appending(ledger, .reserved(third), node: node, actor: alice.descriptor, now: at(360))
        ledger = try GroupLedgerForge.appending(ledger, .released(third.anchor), node: node, now: at(400))
        ledger = try GroupLedgerForge.appending(ledger, .abandoned(second.anchor), node: node, now: at(460))

        // One record of each kind.
        let texts: [GroupLedgerRecord.Kind: (String, String)] = [
            .genesisOpened: ("genesis-opened", "The node owner lets the group be founded for 24 hours. The first record: its previous hash is the origin hash."),
            .cells: ("cells", "The group's two cells by UUID, bound to the definition and the seal they were built for."),
            .active: ("active", "Genesis is done. A founder's receipt holds this record."),
            .declared: ("declared", "A second group declared at runtime. The record carries its canonical definition file bytes (as base64 in JSON) and both hashes."),
            .stopped: ("stopped", "A stop with its reason, here with non-ASCII letters and a dash."),
            .resumed: ("resumed", "A resume carries nothing but the anchor."),
            .reserved: ("reserved", "A creator (Alice) reserves an anchor and names for ten minutes. The actor is the creator, not the node owner."),
            .released: ("released", "The reservation ended without cells."),
            .abandoned: ("abandoned", "A creation that did not finish. The anchor is never used again."),
        ]
        for record in ledger.records {
            guard let (name, text) = texts[record.kind] else { continue }
            cases.append(groupCase("group.ledger-record.\(name)", type: "GroupLedgerRecord", description: text,
                encoded: try jsonEncoder().encode(record), canonical: try record.hashInput(), verdict: "valid",
                related: ["recordHashBase64": try record.recordHash().base64EncodedString(),
                          "sequence": String(record.sequence)]))
        }

        // The head: what the node owner signs.
        let forgedHead = try GroupLedgerForge.head(
            sequence: ledger.head.sequence, headHash: ledger.head.headHash, signer: attacker, claiming: node.descriptor)
        for (name, text, head) in [
            ("empty", "The head of a ledger without records: sequence 0 over the origin hash.", empty.head),
            ("nine-records", "The head over nine records. The signed bytes are the tag and the canonical head without its signature.", ledger.head),
            ("forged", "The same head signed by Mallory while it names the node owner's key.", forgedHead),
        ] {
            cases.append(Case(
                id: "group.ledger-head.\(name)", flow: "group", type: "GroupLedgerHead", description: text,
                excludedTopLevelKeys: ["signature"], encoded: try jsonEncoder().encode(head),
                canonical: try head.signingData(), signer: node.descriptor, signature: head.signature,
                signatureValid: head.signatureIsValid(), verdict: head.signatureIsValid() ? "valid" : GroupLedgerVerdict.badSignature.rawValue,
                related: ["sequence": String(head.sequence)]))
        }

        // Whole ledgers.
        func verdictCase(
            _ name: String, _ text: String, _ candidate: GroupLedger,
            nodeKey: IdentityPublicKeyDescriptor? = nil, knownHeads: [GroupLedgerHead] = []
        ) throws -> Case {
            let input = GroupLedgerVerdictInput(
                records: candidate.records, head: candidate.head, nodeKey: nodeKey ?? node.descriptor, knownHeads: knownHeads)
            let verdict = verifyGroupLedger(
                records: input.records, head: input.head, nodeKey: input.nodeKey, knownHeads: input.knownHeads)
            return groupCase("group.ledger-verdict.\(name)", type: "GroupLedgerVerdictInput", description: text,
                encoded: try jsonEncoder().encode(input), canonical: try CanonicalPayloadEncoder.data(for: input),
                verdict: verdict.rawValue,
                related: ["records": String(input.records.count), "headSequence": String(input.head.sequence)])
        }
        var swapped = stopped.records
        swapped.swapAt(3, 4)
        var altered = stopped.records
        altered[1] = try GroupLedgerForge.altered(altered[1]) { $0["vaultCellUUID"] = "5C0FFA1D-0000-4000-8000-0000000000FF" }
        let unsignedResume = GroupLedgerRecord(
            sequence: stopped.head.sequence + 1, previousRecordHash: stopped.head.headHash, anchor: definition.anchor,
            kind: .resumed, actor: node.descriptor, createdAt: IdentityLinkProtocolService.iso8601(at(300)))
        var otherHistory = try GroupLedgerForge.appending(
            empty, .stopped(definition.anchor, reason: groupLedgerStopReason), node: node, now: at(0))
        for step in 1...4 {
            otherHistory = try GroupLedgerForge.appending(
                otherHistory, step % 2 == 1 ? .resumed(definition.anchor) : .stopped(definition.anchor, reason: groupLedgerStopReason),
                node: node, now: at(Double(step)))
        }
        var withoutVaultCell = founded.records
        withoutVaultCell[1] = try GroupLedgerForge.altered(withoutVaultCell[1]) { $0["vaultCellUUID"] = nil }

        cases.append(try verdictCase("valid", "Nine records of every kind under the node owner's head.", ledger))
        cases.append(try verdictCase("empty", "No records under a head of sequence 0.", empty))
        cases.append(try verdictCase("cut-back-unnoticed", "The ledger cut back to the head the node signed after three records. With no head known from elsewhere this verifies: the stop recorded later is gone. The limit of keeping everything on one node.", founded))
        cases.append(try verdictCase("cut-back-known-head", "The same cut while the head after five records is known from outside the ledger's storage.", founded, knownHeads: [stopped.head]))
        cases.append(try verdictCase("known-head-contained", "The whole ledger with two earlier heads known.", ledger, knownHeads: [founded.head, stopped.head]))
        cases.append(try verdictCase("records-dropped", "The last record taken away under the newest head.", GroupLedger(records: Array(stopped.records.dropLast()), head: stopped.head)))
        cases.append(try verdictCase("reordered", "Two records swapped under the head the node signed.", GroupLedger(records: swapped, head: stopped.head)))
        cases.append(try verdictCase("altered-record", "The cells record pointed at another vault cell.", GroupLedger(records: altered, head: stopped.head)))
        cases.append(try verdictCase("appended-under-old-head", "A resume written by whoever holds the storage, chained correctly, under the old head.", GroupLedger(records: stopped.records + [unsignedResume], head: stopped.head)))
        cases.append(try verdictCase("forged-head", "The same resume under a new head that names the node owner and is signed by Mallory.", GroupLedger(
            records: stopped.records + [unsignedResume],
            head: try GroupLedgerForge.head(sequence: unsignedResume.sequence, headHash: try unsignedResume.recordHash(), signer: attacker, claiming: node.descriptor))))
        cases.append(try verdictCase("other-node-key", "The same resume under a head Mallory signs in her own name.", GroupLedger(
            records: stopped.records + [unsignedResume],
            head: try GroupLedgerForge.head(sequence: unsignedResume.sequence, headHash: try unsignedResume.recordHash(), signer: attacker))))
        cases.append(try verdictCase("replaced-history", "Another history of five records under the node owner's key, while the head of the real one is known.", otherHistory, knownHeads: [stopped.head]))
        cases.append(try verdictCase("known-head-not-the-nodes", "A known head signed by Mallory in her own name is not skipped.", ledger, knownHeads: [try GroupLedgerForge.empty(attacker).head]))
        cases.append(try verdictCase("malformed-cells", "Chain and signature hold, and the cells record has no vault cell.", try GroupLedgerForge.chained(withoutVaultCell, signer: node)))
        cases.append(try verdictCase("step-not-allowed", "Chain and signature hold, and the group is made active without cells.", try GroupLedgerForge.chained([founded.records[2]], signer: node)))
        var backwards = stopped.records
        backwards[4] = try GroupLedgerForge.altered(backwards[4]) { $0["createdAt"] = IdentityLinkProtocolService.iso8601(at(170)) }
        cases.append(try verdictCase("time-went-back", "Chain and signature hold, and the fifth record carries a time earlier than the fourth. Time never moves back along the chain, so a window or reservation that ran out stays run out.", try GroupLedgerForge.chained(backwards, signer: node)))
        var otherBuild = ledger.records
        otherBuild[3] = try GroupLedgerForge.altered(otherBuild[3]) {
            var recorded = try! JSONSerialization.jsonObject(with: Data(base64Encoded: $0["definition"] as! String)!) as! [String: Any]
            recorded["timeZoneID"] = "Mars/Olympus_Mons"
            $0["definition"] = try! JSONSerialization.data(withJSONObject: recorded, options: [.sortedKeys]).base64EncodedString()
        }
        cases.append(try verdictCase("definition-not-accepted", "Chain and signature hold, and the declared record's definition names a time zone no runtime has. The chain binds the bytes: the ledger verifies, and only that group is refused. A definition a build does not accept (or whose anchor, canonical bytes or hashes are not the record's) never makes the ledger malformed.", try GroupLedgerForge.chained(otherBuild, signer: node)))
        cases.append(try verdictCase("cells-twice", "Chain and signature hold, and one group's cells are recorded twice.", try GroupLedgerForge.chained([founded.records[1], founded.records[1]], signer: node)))

        // A founder's receipt held against a ledger.
        let seal = try definition.unsignedSeal()
        guard case .verified(let foundedView) = founded.read(nodeKey: node.descriptor),
              let receipt = foundedView.receipt(for: seal) else {
            throw NSError(domain: "InteropFixturesV1", code: 4, userInfo: [NSLocalizedDescriptionKey: "no receipt"])
        }
        func receiptCase(_ name: String, _ text: String, _ receipt: GroupFoundingReceipt, _ live: GroupLedger) throws -> Case {
            let input = GroupReceiptVerdictInput(receipt: receipt, records: live.records, head: live.head, nodeKey: node.descriptor)
            return groupCase("group.ledger-receipt.\(name)", type: "GroupReceiptVerdictInput", description: text,
                encoded: try jsonEncoder().encode(input), canonical: try CanonicalPayloadEncoder.data(for: input),
                verdict: try groupReceiptVerdict(input))
        }
        cases.append(try receiptCase("valid", "The receipt from the founding (seal, the active record, the head over it) against the ledger six records later.", receipt, ledger))
        cases.append(try receiptCase("truncated", "The same receipt against a ledger that ends before it.", receipt, empty))
        cases.append(try receiptCase("mismatch", "The same receipt against another history under the node owner's key.", receipt, otherHistory))
        cases.append(try receiptCase("invalid", "A receipt whose head Mallory signed in the node owner's name. It says nothing about the ledger.",
            GroupFoundingReceipt(seal: seal, record: receipt.record, head: try GroupLedgerForge.head(
                sequence: receipt.head.sequence, headHash: receipt.head.headHash, signer: attacker, claiming: node.descriptor)), ledger))

        return cases
    }

    /// The verdict on a receipt. The ledger it is held against must verify.
    static func groupReceiptVerdict(_ input: GroupReceiptVerdictInput) throws -> String {
        guard case .verified(let view) = GroupLedger(records: input.records, head: input.head).read(nodeKey: input.nodeKey) else {
            throw NSError(domain: "InteropFixturesV1", code: 5, userInfo: [NSLocalizedDescriptionKey: "the ledger of a receipt case does not verify"])
        }
        return view.verdict(on: input.receipt).rawValue
    }

    static func groupLedgerCanonical(type: String, encoded: Data) throws -> Data? {
        switch type {
        case "GroupLedgerRecord":
            return try JSONDecoder().decode(GroupLedgerRecord.self, from: encoded).hashInput()
        case "GroupLedgerHead":
            return try JSONDecoder().decode(GroupLedgerHead.self, from: encoded).signingData()
        case "GroupLedgerVerdictInput":
            return try CanonicalPayloadEncoder.data(for: try JSONDecoder().decode(GroupLedgerVerdictInput.self, from: encoded))
        case "GroupReceiptVerdictInput":
            return try CanonicalPayloadEncoder.data(for: try JSONDecoder().decode(GroupReceiptVerdictInput.self, from: encoded))
        default:
            return nil
        }
    }
}
