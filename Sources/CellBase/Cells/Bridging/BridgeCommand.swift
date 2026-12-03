// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public enum Command: String, CaseIterable {
    case ready
    case description // = "&description"
    
    //Emit protocol
    case admit
    case agreement
    case feed
    case stopFeed
    case openChannel
    case channelOpened
    case channelRejected
    case closeChannel
    case state
    case emitter // getEmitterWithUUID - this may not be necessary...
    
    case valueForKeypath
    case setValueForKeypath
    
    // Meddle protocol
    case get
    case set
    
    //Absorb protocol
    case connectEmitter
    case absorbFlow
    case removeConnecion
    case dropFlow
    case disconnectAll
    case unsubscribeAll
    // Absorb extension used to lookup statuses of cells connect over a bridge 
    case attachedStatus
    case attachedStatuses
    
    
    //explore protocol
    case keys
    case typeForKey
    
    case sign
    case response
    case none
}

public enum BridgeError: Error, Codable {
    case timeout
    case someError
}

public struct BridgeCommand: Codable {
    public var cmd: String
    public var command: Command {
        get {
            return Command(rawValue: cmd) ?? .none
        }
    }
    /// Only bounded, allowlisted metadata. `cmd` itself is peer-controlled text.
    var diagnosticMetadata: String { "type=\(command.rawValue) cid=\(cid)" }
    public var identity: Identity?
    public var payload: ValueType?
    public var cid: Int
    public var error: BridgeError?
    /// Optional v2 transport metadata. Its absence is the legacy, single-channel protocol.
    public var protocolVersion: Int?
    public var channelID: String?
    public var targetEndpoint: String?
    /// Flow continuity metadata. A sequence is only a watermark; it does not imply replay.
    public var streamID: String?
    public var sequence: UInt64?
    public var resumeFromSequence: UInt64?
    /// Peer reconnect fence, not cryptographic message authentication. Absent on WS/auth frames.
    public var peerGeneration: String?
    /// Advertised only on a description response from a renewal-capable single bridge.
    var supportsInPlaceRenewal: Bool?
    
    enum CodingKeys: String, CodingKey
    {
        case cmd // = "&cmd"
        case cid // = "&cid"
        case identity //= "&identity"
        case protocolVersion = "&protocolVersion"
        case channelID = "&channelID"
        case targetEndpoint = "&targetEndpoint"
        case streamID = "&streamID"
        case sequence = "&sequence"
        case resumeFromSequence = "&resumeFromSequence"
        case peerGeneration = "&peerGeneration"
        case supportsInPlaceRenewal = "&supportsInPlaceRenewal"
        case description = "&description"
        case connectState = "&connectState"
        case agreementState = "&agreementState"
        case agreementPayload = "&agreementPayload"
        case verifiableCredential = "&verifiableCredential"
        case cellConfiguration = "&cellConfiguration"
        case cellReference = "&cellReference"
        case connectContext = "&connectContext"
        case flowElement = "&flowElement"
        case cell = "&cell"
        case keyValue = "&keyValue"
        case setValueState = "&setValueState"
        case setValueResponse = "&setValueResponse"
        
        //client protocol
        case connectEmitter
        case absorbFlow
        case removeConnecion
        case dropFlow
        case disconnectAll 
        case unsubscribeAll
        
        //explore protocol
        case keys
        case typeForKey
        
        case bool
        case float
        case data
        case integer
        
        
        case sign
        case signature = "&signature"
        case object = "&object"
        case number = "&number"
        case string = "&string"
        case list  = "&list"
    }
    //CloudBridgeCommand(cmd: "response", payload: payload, cid: command.cid)
    public init(
        cmd: String,
        identity: Identity? = nil,
        payload: ValueType?,
        cid: Int,
        protocolVersion: Int? = nil,
        channelID: String? = nil,
        targetEndpoint: String? = nil,
        streamID: String? = nil,
        sequence: UInt64? = nil,
        resumeFromSequence: UInt64? = nil,
        peerGeneration: String? = nil
    ) {
        self.cmd = cmd
        self.payload = payload
        self.cid = cid
        self.identity = identity
        self.protocolVersion = protocolVersion
        self.channelID = channelID
        self.targetEndpoint = targetEndpoint
        self.streamID = streamID
        self.sequence = sequence
        self.resumeFromSequence = resumeFromSequence
        self.peerGeneration = peerGeneration
    }
    
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cmd = try values.decode(String.self, forKey: .cmd)
        cid = try values.decode(Int.self, forKey: .cid)
        if CellBase.usesExplicitObjectWire {
            // Opt-in (loopback D252E): malformed present metadata is terminal.
            identity = try values.decodeIfPresent(Identity.self, forKey: .identity)
            protocolVersion = try values.decodeIfPresent(Int.self, forKey: .protocolVersion)
            channelID = try values.decodeIfPresent(String.self, forKey: .channelID)
            targetEndpoint = try values.decodeIfPresent(String.self, forKey: .targetEndpoint)
            streamID = try values.decodeIfPresent(String.self, forKey: .streamID)
            sequence = try values.decodeIfPresent(UInt64.self, forKey: .sequence)
            resumeFromSequence = try values.decodeIfPresent(UInt64.self, forKey: .resumeFromSequence)
            payload = try Self.decodeExplicitPayload(from: values)
        } else {
            identity = try? values.decodeIfPresent(Identity.self, forKey: .identity)
            protocolVersion = try? values.decodeIfPresent(Int.self, forKey: .protocolVersion)
            channelID = try? values.decodeIfPresent(String.self, forKey: .channelID)
            targetEndpoint = try? values.decodeIfPresent(String.self, forKey: .targetEndpoint)
            streamID = try? values.decodeIfPresent(String.self, forKey: .streamID)
            sequence = try? values.decodeIfPresent(UInt64.self, forKey: .sequence)
            resumeFromSequence = try? values.decodeIfPresent(UInt64.self, forKey: .resumeFromSequence)
            payload = Self.decodePayload(from: values)
        }
        peerGeneration = try values.decodeIfPresent(String.self, forKey: .peerGeneration)
        supportsInPlaceRenewal = try values.decodeIfPresent(Bool.self, forKey: .supportsInPlaceRenewal)
    }
    
    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(cmd, forKey: .cmd)
        try container.encode(cid, forKey: .cid)
        if identity != nil {
            try container.encode(identity, forKey: .identity)
        }
        try container.encodeIfPresent(protocolVersion, forKey: .protocolVersion)
        try container.encodeIfPresent(channelID, forKey: .channelID)
        try container.encodeIfPresent(targetEndpoint, forKey: .targetEndpoint)
        try container.encodeIfPresent(streamID, forKey: .streamID)
        try container.encodeIfPresent(sequence, forKey: .sequence)
        try container.encodeIfPresent(resumeFromSequence, forKey: .resumeFromSequence)
        try container.encodeIfPresent(peerGeneration, forKey: .peerGeneration)
        try container.encodeIfPresent(supportsInPlaceRenewal, forKey: .supportsInPlaceRenewal)
        if let payload = payload {
            switch payload {
            case let .description(value):
                try container.encode(value, forKey: .description)
                
            case let .flowElement(value):
                try container.encode(value, forKey: .flowElement)
                
            case let .connectState(value):
                try container.encode(value, forKey: .connectState)
                
            case let .contractState(value):
                try container.encode(value, forKey: .agreementState)
                
            case let .agreementPayload(value):
                try container.encode(value, forKey: .agreementPayload)
                
            case let .verifiableCredential(value):
                try container.encode(value, forKey: .verifiableCredential)
                
            case let .keyValue(value):
                try container.encode(value, forKey: .keyValue)
                
            case let .setValueState(value):
                try container.encode(value, forKey: .setValueState)
            case let .setValueResponse(value):
                try container.encode(value, forKey: .setValueResponse)
                
            case let .signData(value):
                try container.encode(value, forKey: .sign)
                
            case let .signature(value):
                try container.encode(value, forKey: .signature)
                
            case let .object(value):
                if CellBase.usesExplicitObjectWire { try container.encode(WireObject(value), forKey: .object) }
                else { try container.encode(value, forKey: .object) }
                
            case let .list(value):
                try container.encode(value, forKey: .list)
                
            case let .string(value):
                try container.encode(value, forKey: .string)
                
            case let .number(value):
                try container.encode(value, forKey: .number)
                

                
//            default:
            case let .bool(value):
                try container.encode(value, forKey: .bool)
            case let .integer(value):
                try container.encode(value, forKey: .integer)
            case let .float(value):
                try container.encode(value, forKey: .float)
            case let .data(value):
                try container.encode(value, forKey: .data)
            case let .cellConfiguration(value):
                try container.encode(value, forKey: .cellConfiguration)
            case let .cellReference(value):
                try container.encode(value, forKey: .cellReference)
            case let .identity(value):
                try container.encode(value, forKey: .identity)
            case let .connectContext(value):
                try container.encode(value, forKey: .connectContext)
            case let .cell(value):
                try container.encode(value, forKey: .cell)
            case .null:
                break
            }
        }
    }

    /// Loopback D252E order: connectContext is a validated payload key there.
    private static var explicitPayloadDecodingKeys: [CodingKeys] {
        var keys = payloadDecodingKeys
        keys.insert(.connectContext, at: (keys.firstIndex(of: .integer) ?? keys.endIndex - 1) + 1)
        return keys
    }

    private static let payloadDecodingKeys: [CodingKeys] = [
        .agreementPayload,
        .description,
        .connectState,
        .agreementState,
        .verifiableCredential,
        .flowElement,
        .object,
        .list,
        .string,
        .number,
        .float,
        .data,
        .bool,
        .integer,
        .cellReference,
        .cellConfiguration,
        .cell,
        .keyValue,
        .setValueState,
        .setValueResponse,
        .sign,
        .signature,
        .connectEmitter,
        .absorbFlow,
        .removeConnecion,
        .dropFlow,
        .disconnectAll,
        .unsubscribeAll,
        .keys,
        .typeForKey
    ]

    private static func decodePayload(
        from values: KeyedDecodingContainer<CodingKeys>
    ) -> ValueType? {
        for key in payloadDecodingKeys {
            if let typedValue = try? values.decodeIfPresent(ValueType.self, forKey: key) {
                return typedValue
            }
        }
        return nil
    }

    private static func decodeExplicitPayload(
        from values: KeyedDecodingContainer<CodingKeys>
    ) throws -> ValueType? {
        var selected: ValueType?
        // Keep the legacy key priority, but validate every present known payload.
        // An invalid field cannot become absent because another field decodes.
        for key in explicitPayloadDecodingKeys {
            if values.contains(key), try !values.decodeNil(forKey: key) {
                let value = try ValueTypeCodec.decodeWireValue(from: values.superDecoder(forKey: key), marker: key.rawValue)
                if selected == nil { selected = value }
            }
        }
        return selected
    }
}
