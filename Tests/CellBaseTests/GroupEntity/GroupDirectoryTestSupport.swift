// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
import CellBaseTestSupport
@_spi(Testing) @_spi(CellRuntimeRecovery) @testable import CellBase

/// What the node directory suites share: the directory as a client reaches
/// it, by endpoint, its keys as the node owner and as admitted people call
/// them, and groups declared through it.
class GroupDirectoryTestCase: GroupHostStartTestCase {
    typealias DirectoryField = GroupDirectoryCell.Field

    static let directoryEndpoint = "cell:///\(GroupNames.directoryCellName)"

    /// The directory of the current process, resolved by endpoint as a
    /// client asks for it.
    func directory(as requester: Identity) async throws -> GroupDirectoryCell {
        let found = try await resolver.cellAtEndpoint(endpoint: Self.directoryEndpoint, requester: requester)
        return try XCTUnwrap(found as? GroupDirectoryCell, "cell:///Groups is not the node directory")
    }

    /// `key` set as `requester`. The answer must be an object.
    @discardableResult
    func directorySet(_ key: String, _ payload: Object, as requester: Identity) async throws -> Object {
        let cell = try await directory(as: requester)
        let answer = try await cell.set(keypath: key, value: .object(payload), requester: requester)
        guard case .object(let object)? = answer else {
            throw GroupEntityTestFailure(what: "\(key) answered \(String(describing: answer))")
        }
        return object
    }

    func directoryGet(_ key: String, as requester: Identity) async throws -> Object {
        let cell = try await directory(as: requester)
        let answer = try await cell.get(keypath: key, requester: requester)
        guard case .object(let object) = answer else {
            throw GroupEntityTestFailure(what: "\(key) answered \(answer)")
        }
        return object
    }

    /// The code a refused directory call throws, or nil when it went through.
    func directoryRefusal(_ body: () async throws -> Any) async -> String? {
        do {
            _ = try await body()
            return nil
        } catch let error as GroupDirectoryError {
            return error.reasonCode
        } catch let error as CellAuthorizationError {
            if case .denied(let decision) = error { return decision.reasonCode ?? "denied" }
            return "denied"
        } catch {
            return "\(error)"
        }
    }

    /// The grants of the directory's template, as a person asks for them.
    func directoryGrants(creation: Bool = false) -> [Grant] {
        var grants = GroupDirectoryContract.readKeys.map { Grant(keypath: $0, permission: "r---") }
        grants += GroupDirectoryContract.writeKeys.map { Grant(keypath: $0, permission: "-w--") }
        if creation {
            grants += GroupDirectoryContract.creationKeys.map { Grant(keypath: $0, permission: "-w--") }
        }
        return grants
    }

    /// Asks the directory for its contract as `identity`; with `approvedBy`,
    /// the node owner approves it.
    func admitToDirectory(
        _ identity: Identity, creation: Bool = false, approvedBy approver: Identity? = nil
    ) async throws -> AgreementState {
        let cell = try await directory(as: identity)
        let request = Agreement(owner: cell.storedOwnerIdentity)
        request.name = "Groups"
        request.grants = directoryGrants(creation: creation)
        request.conditions = [GroupDirectoryCell.admissionCondition]
        request.duration = 60 * 60
        if let approver {
            return await cell.addAgreement(request, for: identity, authorizedBy: approver)
        }
        return await cell.addAgreement(request, for: identity)
    }

    /// The node owner declares a group through the directory: prepare, then
    /// confirm. Returns the definition and the confirm's answer.
    func declareThroughTheDirectory(
        slug: String, displayName: String, founders: [Identity],
        ownershipTemplateID: String = OwnershipAgreement.oneAlone.templateID
    ) async throws -> (definition: GroupDefinition, answer: Object) {
        let prepared = try await directorySet(GroupDirectoryContract.declarePrepare, [
            DirectoryField.slug: .string(slug),
            DirectoryField.displayName: .string(displayName),
            DirectoryField.ownershipTemplateID: .string(ownershipTemplateID),
            DirectoryField.founders: .list(try founders.map { GroupEntityCell.descriptorValue(try descriptor($0)) }),
        ], as: nodeOwner)
        guard case .data(let json)? = prepared[DirectoryField.definitionJSON] else {
            throw GroupEntityTestFailure(what: "declare.prepare gave no definition: \(prepared)")
        }
        let definition = try GroupDefinition.decodeRecorded(json)
        let answer = try await directorySet(
            GroupDirectoryContract.declareConfirm, [DirectoryField.definitionJSON: .data(json)], as: nodeOwner)
        return (definition, answer)
    }

    /// The stage of a group the directory declared, as the current host runs
    /// it. Its founders are the given identities; its keys are custody's.
    func declaredStage(_ definition: GroupDefinition, founders: [Identity]) async throws -> GroupStage {
        let foundOwner = await vault.identity(for: definition.anchor.ownerContext, makeNewIfNotFound: false)
        let foundCustodian = await vault.identity(for: definition.anchor.custodianContext, makeNewIfNotFound: false)
        let cellOwner = try XCTUnwrap(foundOwner, "custody holds no cell owner for the group")
        let custodian = try XCTUnwrap(foundCustodian, "custody holds no custodian for the group")
        return try await stageOnCurrentNode(
            parties: Parties(founders: founders, custodian: custodian, cellOwner: cellOwner),
            definition: definition, verifier: nil)
    }

    /// The rows of `groups.mine` as `requester` reads them.
    func myGroups(as requester: Identity) async throws -> [Object] {
        rows(try await directoryGet(GroupDirectoryContract.mine, as: requester)[DirectoryField.groups])
    }

    func receipt(in row: Object) throws -> GroupFoundingReceipt {
        guard case .data(let json)? = row[DirectoryField.receiptJSON] else {
            throw GroupEntityTestFailure(what: "the row holds no receipt: \(row)")
        }
        return try JSONDecoder().decode(GroupFoundingReceipt.self, from: json)
    }

    func verdict(_ receipt: GroupFoundingReceipt, as requester: Identity) async throws -> String? {
        let answer = try await directorySet(
            GroupDirectoryContract.verify,
            [DirectoryField.receiptJSON: .data(try JSONEncoder().encode(receipt))], as: requester)
        guard case .string(let verdict)? = answer[DirectoryField.verdict] else { return nil }
        return verdict
    }

    /// The node's TrustedIssuers, owned by the node owner, at the endpoint
    /// relying conditions read.
    @discardableResult
    func registerTrustedIssuers(owner: Identity? = nil) async throws -> TrustedIssuerCell {
        let cell = await TrustedIssuerCell(owner: owner ?? nodeOwner)
        try await resolver.registerNamedEmitCell(
            name: "TrustedIssuers", emitCell: cell, scope: .scaffoldUnique, identity: owner ?? nodeOwner)
        return cell
    }
}
