// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation


public struct FlowElement : Codable, /*Hashable, */Identifiable {
    
    public var id = UUID.init().uuidString // Just to yank it in... maybe consider removing this...
    public var title: String
    public var topic: String
    public var content: FlowElementValueType
    public var properties: FlowElement.Properties?
    public var origin: String? // uri refering to the cell the feed item originated in (optional)

    /// Antall ganger dette elementet har blitt videresendt gjennom en
    /// topic-intercept. Et register som *trigger skriv* kan skape semantiske
    /// lokker: handteringen skriver til en malcelle, malcellen emitterer flow,
    /// og flyten kommer tilbake. overflowState vokter bufferoverlop, ikke sykler.
    ///
    /// Grensen handheves i GeneralCell sin dispatch. Telleren virker bare naar
    /// handteringer som lager NYE elementer forer den videre - se
    /// FlowElement.continuing(from:).
    public var hops: Int = 0

    /// The sending cell's signature, when it signs. Optional and ignored by
    /// receivers that predate it. Check it with `CellOriginVerifier`; its mere
    /// presence proves nothing.
    public var originProof: CellOriginProof?

    enum CodingKeys: String, CodingKey {
        case id
        case title
        case topic
        case content
        case properties
        case origin
        case hops
        case originProof
    }
    public struct Properties: Codable, Hashable {
        public var mimetype: String? = nil
        public var type: FlowElementType
        public var contentType: FlowElementContentType? // Tell us what the contents value represent
        
        public init(mimetype: String? = nil, type: FlowElementType, contentType: FlowElementContentType?) {
            self.mimetype = mimetype
            self.type = type
            self.contentType = contentType
        }
    }
    
    public static func == (lhs: FlowElement, rhs: FlowElement) -> Bool {
        return lhs.id == rhs.id
    }

    /// Lager et nytt element som viderefoerer hopp-telleren fra et innkommende.
    /// En handtering som konstruerer et nytt FlowElement som svar paa et annet
    /// MAA bruke denne - ellers nullstilles telleren og lokkevernet er borte.
    public func continuing(from source: FlowElement) -> FlowElement {
        var element = self
        element.hops = source.hops
        return element
    }
    
    public init() { // for testing
        self.id = UUID.init().uuidString
        self.title = "Test FlowElement title"
        self.content = .string("FlowElement content string")
        self.properties = Properties(type: .content, contentType: .dslv17)
        self.topic = "*"
    }
    
    public init(id: String = UUID.init().uuidString, title: String, content: FlowElementValueType, properties: Properties? ) { // for testing
        self.id = id
        self.title = title
        self.content = content
        self.properties = properties
        self.topic = "*"
    }
    
    public init(from decoder: Decoder) throws {
        if CellBase.usesExplicitObjectWire { try self.init(explicitFrom: decoder) }
        else { try self.init(legacyFrom: decoder) }
    }

    /// Loopback D252E/D256 strict decoder (opt-in `.explicitEntries`).
    private init(explicitFrom decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        topic = try values.decodeIfPresent(String.self, forKey: .topic) ?? "*"
        title = try values.decode(String.self, forKey: .title)
        properties = try values.decodeIfPresent(Properties.self, forKey: .properties)
        origin = try values.decodeIfPresent(String.self, forKey: .origin)
        // Persisterte elementer fra for denne endringen har ingen hops-nokkel.
        hops = try values.decodeIfPresent(Int.self, forKey: .hops) ?? 0
        originProof = try values.decodeIfPresent(CellOriginProof.self, forKey: .originProof)
        // Preserve legacy absent/null content without hiding a malformed present value.
        guard values.contains(.content), try !values.decodeNil(forKey: .content) else {
            content = .string("Decoding error")
            return
        }
        switch properties?.contentType {
        case .string:
            let decoded = try values.decode(String.self, forKey: .content)
            content = .string(decoded)
        case .dslv17:
            let decoded = try values.decode(WireObject.self, forKey: .content).value
            content = .object(decoded)
        case .rdf:
            let decoded = try values.decode(WireObject.self, forKey: .content).value
            content = .object(decoded)
        case .base64:
            let decoded = try values.decode(String.self, forKey: .content)
            guard let decodedData = Data(base64Encoded: decoded) else {
                throw Swift.DecodingError.dataCorrupted(
                    Swift.DecodingError.Context(
                        codingPath: values.codingPath + [CodingKeys.content],
                        debugDescription: "Expected base64 encoded flow content"
                    )
                )
            }
            content = .data(decodedData)
        case .html:
            let decoded = try values.decode(WireObject.self, forKey: .content).value
            content = .object(decoded)
        case .httpRedirect:
            let decoded = try values.decode(String.self, forKey: .content)
            content = .string(decoded)
        case .login:
            let decoded = try values.decode(WireObject.self, forKey: .content).value
            content = .object(decoded)
        case .experienceTemplate:
            let decoded = try values.decode(WireObject.self, forKey: .content).value
            content = .object(decoded)
        case .object:
            let decoded = try values.decode(WireObject.self, forKey: .content).value
            content = .object(decoded)

        case .none:
            // Without a declared content type, preserve valid producer JSON.
            // Nested errors must still reach the bridge's terminal boundary.
            content = try Self.decodeUntypedContent(from: values.superDecoder(forKey: .content))
        }
    }

    /// main's decoder (default `.legacyInference`).
    private init(legacyFrom decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        if let localLabel = try? values.decode(String.self, forKey: .topic) {
        topic = localLabel
        } else {
            topic = "*"
        }
        title = try values.decode(String.self, forKey: .title)
        properties = try? values.decode(Properties.self, forKey: .properties)
        origin = try? values.decodeIfPresent(String.self, forKey: .origin)
        // Persisterte elementer fra for denne endringen har ingen hops-nokkel.
        hops = (try? values.decodeIfPresent(Int.self, forKey: .hops)) as? Int ?? 0
        // An unreadable proof leaves the element unsigned, never unreadable.
        originProof = try? values.decodeIfPresent(CellOriginProof.self, forKey: .originProof)
        do {
        switch properties?.contentType {
        case .string:
            let decoded = try values.decode(String.self, forKey: .content)
            content = .string(decoded)
        case .dslv17:
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)
        case .rdf:
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)
        case .base64:
            let decoded = try values.decode(String.self, forKey: .content)
            guard let decodedData = Data(base64Encoded: decoded) else {
                throw Swift.DecodingError.dataCorrupted(
                    Swift.DecodingError.Context(
                        codingPath: values.codingPath + [CodingKeys.content],
                        debugDescription: "Expected base64 encoded flow content"
                    )
                )
            }
            content = .data(decodedData)
        case .html:
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)
        case .httpRedirect:
            let decoded = try values.decode(String.self, forKey: .content)
            content = .string(decoded)
        case .login:
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)
        case .experienceTemplate:
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)
        case .object:
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)

        case .none:
            CellBase.diagnosticLog("Untyped FlowElement content", domain: .flow)
            let decoded = try values.decode(Object.self, forKey: .content)
            content = .object(decoded)
        }
        } catch {
            CellBase.diagnosticLog("Decoding feed item content failed with error: \(error)", domain: .flow)
            content = .string("Decoding error")
        }
    }
    
    private static func decodeUntypedContent(from decoder: Decoder) throws -> FlowElementValueType {
        let scalar = try decoder.singleValueContainer()
        if let value = try? scalar.decode(Bool.self) { return .bool(value) }
        if let value = try? scalar.decode(Int.self) { return .number(value) }
        if let value = try? scalar.decode(String.self) { return .string(value) }
        if (try? decoder.unkeyedContainer()) != nil {
            return .list(try ValueTypeList(from: decoder))
        }
        return .object(try WireObject(from: decoder).value)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(topic, forKey: .topic)
        try container.encode(properties, forKey: .properties)
        if origin != nil {
            try container.encode(origin, forKey: .origin)
        }
        if hops != 0 {
            try container.encode(hops, forKey: .hops)
        }
        try container.encodeIfPresent(originProof, forKey: .originProof)
        switch content {
        case let .string(value):
            try container.encode(value, forKey: .content)
        case let .object(value):
            if CellBase.usesExplicitObjectWire { try container.encode(WireObject(value), forKey: .content) }
            else { try container.encode(value, forKey: .content) }
        case let .list(value):
            try container.encode(value, forKey: .content)
        case let .data(value):
            try container.encode(value, forKey: .content)
        case let .number(value):
            try container.encode(value, forKey: .content)
        case let .bool(value):
            try container.encode(value, forKey: .content)
        }
        
    }
    
}
