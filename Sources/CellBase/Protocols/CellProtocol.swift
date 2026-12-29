// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

public protocol CellProtocol: Absorb, Emit, Meddle, Explore, GroupProtocol {}

public protocol Absorb {
    func attach(emitter: Emit, label: String, requester: Identity) async throws -> ConnectState
    func absorbFlow(label: String, requester: Identity) async throws// gets the labeled cell publishers feed publisher and start responding to it
    func detach(label: String, requester: Identity)
    func dropFlow(label: String, requester: Identity)
    func dropAllFlows(requester: Identity)
    func detachAll(requester: Identity)
    func attachedStatus(for label: String, requester: Identity) async throws -> ConnectionStatus
    func attachedStatuses(requester: Identity) async throws -> [ConnectionStatus]
}

/// A protocol boundary for requesters, not a sandbox for arbitrary Swift modules.
/// Direct mutation of runtime policy belongs to trusted host composition code.
public protocol Emit: AnyObject {
    
    func flow(requester: Identity) async throws -> AnyPublisher<FlowElement, Error>
    
    func admit(context: ConnectContext) async -> ConnectState 
    func close(requester: Identity)
    func addAgreement(_ contract: Agreement, for identity: Identity) async throws -> AgreementState
    /// Presents an owner-signed, cell-bound Contract for its proven subject.
    /// Local and remote (bridged) cells consume it through this same call.
    func acceptExternallySignedAgreement(_ contract: Contract, for identity: Identity) async throws -> AgreementState
    /// Presents an owner-signed, cell-bound revocation. The owner signature is
    /// the authority; `requester` only identifies who delivered it.
    func acceptExternallySignedRevocation(_ revocation: ContractRevocation, requester: Identity) async throws -> Bool
    func advertise(for requester: Identity) async throws -> AnyCell
    func state(requester: Identity) async throws -> ValueType
    var uuid: String { get }
    var agreementTemplate: Agreement { get set } // Must be protected with access control
    var identityDomain: String { get }
    var cellScope: CellUsageScope { get set } // Must be protected with access control
    var persistancy: Persistancy { get set }
    func getOwner(requester: Identity) async throws -> Identity
    func getEmitterWithUUID(_ uuid: String, requester: Identity) async -> Emit?
    
}

public extension Emit {
    /// Emitters without an authorization store cannot install a contract.
    func acceptExternallySignedAgreement(_ contract: Contract, for identity: Identity) async throws -> AgreementState {
        .rejected
    }

    func acceptExternallySignedRevocation(_ revocation: ContractRevocation, requester: Identity) async throws -> Bool {
        false
    }
}

//public protocol Lookupable {
//    func valueForKey(key: String, requester: Identity) async throws -> ValueType
//    func setValueForKey(key: String, value: AnyPublisher<ValueType, Never>, requester: Identity) -> AnyPublisher<SetValueState, Error>
//}

public protocol Meddle {
    func get(keypath: String, requester: Identity) async throws -> ValueType
    func set(keypath: String, value: ValueType, requester: Identity) async throws -> ValueType?
}



public protocol Explore {
    func keys(requester: Identity) async throws -> [String]
    func typeForKey(key: String, requester: Identity) async throws -> ValueType
}

public protocol GroupProtocol {
    func isMember(identity: Identity, requester: Identity) async -> Bool
}
