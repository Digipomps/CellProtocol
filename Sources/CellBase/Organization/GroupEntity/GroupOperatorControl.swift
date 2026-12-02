// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

// Stop and resume of one group, as its operator asks for them.
//
// There is no side door. The control asks the group's vault cell for the
// operator Agreement, which the cell signs only for the node owner the host
// was made with, and then sets `operate.stop` or `operate.resume` under that
// contract, as any other caller would. The vault writes the stop to the node
// ledger, signed by the node owner, before it takes effect, and lifts only a
// stop the ledger holds. A stop the node's configuration holds is not lifted
// by anyone: the resume answers that the group is still stopped.
//
// Reading `operate.state` needs the same contract; it says whether the group
// is stopped and nothing about its owners, roles or journal.

/// Why the control could not do what it was asked.
public enum GroupOperatorControlError: Error, Equatable, Sendable {
    /// The host runs no group under this anchor.
    case notRegistered
    /// The group has no vault cell in this process: it was refused before
    /// its cells were restored, or was never founded here.
    case vaultUnavailable
    /// The vault cell did not sign the operator contract for this identity.
    /// Only the node owner is the operator.
    case agreementRejected
    /// The reason is shorter or longer than a stop record takes, or holds
    /// characters it does not take. Nothing was asked of the cell.
    case reasonInvalid
    /// The cell refused the call. The code is the cell's own.
    case refused(String)
}

/// What `operate.state` says.
public struct GroupOperatorState: Equatable, Sendable {
    public let stopped: Bool
    /// True when the node ledger holds the stop.
    public let recorded: Bool
    public let stoppedAt: String?
    /// The refusal code the vault is held under, if any.
    public let refusal: String?
    /// The id of the cell's own stop record, on an answer to a stop.
    public let receiptID: String?
    /// True when the group runs on a test host: its clock is fixed and its
    /// keys are software keys. Never true on a production host.
    public let testHost: Bool
}

public struct GroupOperatorControl: Sendable {
    /// How long one operator contract lasts. It is asked for at each call.
    public static let contractDuration = 60 * 60

    private let host: GroupEntityHost

    public init(host: GroupEntityHost) {
        self.host = host
    }

    /// Stops `anchor` as `operatorIdentity`. Stopping a group that is
    /// stopped changes nothing.
    @discardableResult
    public func stop(_ anchor: GroupAnchor, reason: String, as operatorIdentity: Identity) async throws -> GroupOperatorState {
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GroupLedgerRecord.reasonLengths.contains(trimmed.count), GroupLedgerRecord.isReason(trimmed) else {
            throw GroupOperatorControlError.reasonInvalid
        }
        let cell = try await contractedVault(anchor, for: operatorIdentity)
        return try await call {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateStop,
                value: .object([OrganizationVaultCell.OperateField.reason: .string(trimmed)]),
                requester: operatorIdentity)
        }
    }

    /// Lifts the ledger's stop of `anchor` as `operatorIdentity`. The vault
    /// verifies itself from storage again before it serves.
    @discardableResult
    public func resume(_ anchor: GroupAnchor, as operatorIdentity: Identity) async throws -> GroupOperatorState {
        let cell = try await contractedVault(anchor, for: operatorIdentity)
        return try await call {
            try await cell.set(
                keypath: OrganizationVaultCellContract.operateResume, value: .object([:]),
                requester: operatorIdentity)
        }
    }

    /// Whether `anchor` is stopped, as the operator reads it.
    public func state(of anchor: GroupAnchor, as operatorIdentity: Identity) async throws -> GroupOperatorState {
        let cell = try await contractedVault(anchor, for: operatorIdentity)
        return try await call {
            try await cell.get(keypath: OrganizationVaultCellContract.operateState, requester: operatorIdentity)
        }
    }

    /// The group's vault cell, as the host recorded it, with an operator
    /// contract signed for `operatorIdentity`.
    private func contractedVault(_ anchor: GroupAnchor, for operatorIdentity: Identity) async throws -> OrganizationVaultCell {
        guard let entry = host.entry(for: anchor) else {
            throw GroupOperatorControlError.notRegistered
        }
        guard let uuid = entry.state.vaultCellUUID,
              let cell = await host.resolver.liveNamedCell(named: entry.definition.names.vault) as? OrganizationVaultCell,
              cell.uuid == uuid else {
            throw GroupOperatorControlError.vaultUnavailable
        }
        let request = Agreement(owner: cell.storedOwnerIdentity)
        request.name = "Organization vault operator"
        request.signatories = [operatorIdentity]
        request.grants = OrganizationVaultCell.operatorGrants.map {
            Grant($0.description, keypath: $0.keypath, permission: $0.permission)
        }
        request.conditions = [OrganizationVaultCell.operatorCondition]
        request.duration = Self.contractDuration
        guard await cell.addAgreement(request, for: operatorIdentity) == .signed else {
            throw GroupOperatorControlError.agreementRejected
        }
        return cell
    }

    private func call(_ body: () async throws -> ValueType?) async throws -> GroupOperatorState {
        let answer: ValueType?
        do {
            answer = try await body()
        } catch let error as OrganizationVaultCellError {
            throw GroupOperatorControlError.refused(error.reasonCode)
        } catch is CellAuthorizationError {
            throw GroupOperatorControlError.agreementRejected
        }
        guard case .object(let object)? = answer else {
            throw GroupOperatorControlError.refused("denied")
        }
        typealias Field = OrganizationVaultCell.OperateField
        func text(_ key: String) -> String? {
            if case .string(let value)? = object[key] { return value }
            return nil
        }
        return GroupOperatorState(
            stopped: object[Field.stopped] == .bool(true),
            recorded: object[Field.recorded] == .bool(true),
            stoppedAt: text(Field.stoppedAt),
            refusal: text(Field.refusal),
            receiptID: text(Field.receiptID),
            testHost: object[Field.testHost] == .bool(true))
    }
}
