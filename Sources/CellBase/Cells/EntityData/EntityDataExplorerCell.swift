// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

/// A template instance owns one browsing session. Only GeneralCell metadata is Codable.
/// No anchor value is installed in the cell's storage, contracts or Flow.
public final class EntityDataExplorerCell: GeneralCell {
    private static let pageSize = 200
    private static let source = "EntityAnchor på dette stedet"
    private static let role = "rolle ikke oppgitt"
    private static let topic = "entityDataExplorer"

    // Serialize initial load, user gestures and invalidations across suspended reads.
    private let gate = ContextTransactionGate()
    private var anchor: GeneralCell?
    private var subscription: AnyCancellable?
    private var emit: ((FlowElement) -> Void)?
    private var rows: [Row] = []
    private var detail: Object = [:]
    private var search = ""
    private var tab = "fields"
    private var notice = ""

    private static func isTimestamp(_ text: String) -> Bool {
        guard text.dropFirst(10).first == "T" else { return false }
        let formatter = ISO8601DateFormatter()
        if text.contains(".") { formatter.formatOptions.insert(.withFractionalSeconds) }
        return formatter.date(from: text) != nil
    }

    override func requiresOwnerProof(at keypath: String, access: String) -> Bool { true }

    public override func validateAccess(_ requestedAccess: String, at keypath: String, for identity: Identity) async -> Bool {
        let decision = await authorizationDecision(requestedAccess: requestedAccess, at: keypath, for: identity)
        // GeneralCell includes a proven, active same-entity link in ownerProof.
        return decision.allowed && decision.path == .ownerProof
    }

    public override func state(requester: Identity) async throws -> ValueType {
        try await get(keypath: "state", requester: requester)
    }

    public override func installCellRuntimeBindingsForAccess() async throws {
        let principal = storedOwnerIdentity
        emit = await makeCellOwnedFlowEmitterForRuntimeBinding(requester: principal)
        let string = ExploreContract.schema(type: "string")
        let bool = ExploreContract.schema(type: "bool")
        let integer = ExploreContract.schema(type: "integer")
        let row = ExploreContract.objectSchema(properties: [
            "id": string, "parentID": string, "level": integer, "leadingInset": integer,
            "hasChildren": bool, "expanded": bool, "label": string, "type": string,
            "summary": string, "valueText": string, "status": string, "sourceLabel": string, "role": string
        ])
        let state = ExploreContract.objectSchema(properties: [
            "rows": ExploreContract.listSchema(item: row), "selectedID": string,
            "breadcrumb": string, "search": string, "notice": string, "activeTab": string,
            "tabs": ExploreContract.listSchema(item: ExploreContract.objectSchema(properties: ["id": string, "title": string])),
            "detail": ExploreContract.objectSchema(properties: [
                "keypath": string, "type": string, "summary": string, "status": string, "sourceLabel": string,
                "role": string, "revision": integer, "revisionLabel": string, "rawJSON": string,
                "fields": ExploreContract.listSchema(item: row)
            ])
        ])
        await registerExploreContract(requester: principal, key: "state", method: .get, input: .null,
                                      returns: state, permissions: ["r---"], required: false,
                                      description: .string("Owner's transient EntityAnchor tree and selection."))
        await addInterceptForGet(requester: principal, key: "state") { [weak self] _, requester in
            guard let self else { throw KeypathStorageErrors.noStorage }
            return try await self.perform("state", .null, requester)
        }
        let actions: [(String, ValueType, String)] = [
            ("expansionAction", ExploreContract.objectSchema(properties: ["nodeID": string, "expanded": bool],
                requiredKeys: ["nodeID", "expanded"]), "Open or close one level."),
            ("selectionAction", ExploreContract.objectSchema(properties: ["nodeID": string],
                requiredKeys: ["nodeID"]), "Inspect a visible node or load the next page."),
            ("search", string, "Filter loaded paths and values."),
            ("selectTab", ExploreContract.objectSchema(properties: ["id": string, "selectedValue": string]),
             "Show fields or source JSON.")
        ]
        for (key, input, description) in actions {
            await registerSet(key: key, owner: principal, input: input, returns: state, permissions: ["-w--"],
                              flowEffects: [ExploreContract.flowEffect(trigger: .set, topic: Self.topic, contentType: "object")],
                              description: .string(description)) { [weak self] requester, payload in
                guard let self else { throw KeypathStorageErrors.noStorage }
                return try await self.perform(key, payload, requester)
            }
        }
    }

    private func perform(_ key: String, _ payload: ValueType, _ requester: Identity) async throws -> ValueType {
        let access = key == "state" ? "r---" : "-w--"
        await gate.enter()
        do {
            guard await validateAccess(access, at: key, for: requester) else { throw KeypathStorageErrors.denied }
            if anchor == nil { await connect() }
            if key != "state" { try await apply(key, payload) }
            // The resolver may have followed a same-entity link to the anchor.
            // A cached projection must not keep that link alive after revocation.
            if let anchor {
                let access = await anchor.authorizationDecision(requestedAccess: "r---", at: "feed", for: owner)
                guard access.allowed, access.path == .ownerProof else { throw KeypathStorageErrors.denied }
            }
            guard await validateAccess(access, at: key, for: requester) else { throw KeypathStorageErrors.denied }
            let result = snapshot()
            if key != "state" { publishChange() }
            await gate.leave()
            return result
        } catch {
            await gate.leave()
            throw error
        }
    }

    private func connect() async {
        do {
            guard let resolver = CellBase.defaultCellResolver,
                  let source = try await resolver.cellAtEndpoint(endpoint: "cell:///EntityAnchor", requester: owner) as? GeneralCell,
                  source !== self else { throw KeypathStorageErrors.noStorage }
            let decision = await source.authorizationDecision(requestedAccess: "r---", at: "feed", for: owner)
            guard decision.allowed, decision.path == .ownerProof else { throw KeypathStorageErrors.denied }
            let keys = try await source.keys(requester: owner)
            let contracts = try await source.operationContracts(requester: owner)
            // Some GETs are commands (e.g. reloadStorage). Only declared reads are roots.
            let readable = Set(contracts.compactMap { contract -> String? in
                guard case let .object(fields) = contract, fields["method"] == .string("get"),
                      case let .list(permissions)? = fields["permissions"], permissions.contains(.string("r---"))
                else { return nil }
                return ExploreContract.string(from: fields["key"])
            })
            let roots = keys.filter { readable.contains($0) && !$0.contains(".") && !$0.isEmpty }.sorted()
            let feed = try await source.flow(requester: owner)
            subscription = feed.sink(receiveCompletion: { [weak self] _ in
                Task { await self?.disconnected() }
            }, receiveValue: { [weak self] event in
                guard event.topic == "entity", case let .object(content) = event.content,
                      case let .string(path)? = content["keypath"], !path.isEmpty else { return }
                Task { await self?.refresh(path) }
            })
            anchor = source
            notice = roots.isEmpty ? "Ingen lesbare toppnøkler i kontrakten." : ""
            rows = []
            for key in roots {
                let root = Row(id: key, label: key)
                rows.append(await read(root).row)
            }
        } catch {
            notice = Self.failure(error).message
        }
    }

    private func disconnected() async {
        await gate.enter()
        subscription = nil
        anchor = nil
        rows = []
        detail = [:]
        notice = Status.unavailable.message
        publishChange()
        await gate.leave()
    }

    private func publishChange() {
        var event = FlowElement(title: "Entitetsdata", content: .object(["keypath": .string("state")]),
                                properties: .init(type: .content, contentType: .object))
        event.topic = Self.topic
        emit?(event)
    }

    private enum Status: String {
        case available, denied, unavailable
        var message: String {
            switch self {
            case .available: return "Tilgjengelig"
            case .denied: return "Ingen tilgang"
            case .unavailable: return "Kilden er utilgjengelig"
            }
        }
    }

    private static func failure(_ error: Error) -> Status {
        switch error {
        case KeypathStorageErrors.denied, CellAuthorizationError.denied, FlowError.denied: return .denied
        default: return .unavailable
        }
    }

    private struct Row {
        let id: String
        let label: String
        var parentID = ""
        var level = 1
        var type = ""
        var summary = ""
        var valueText: String?
        var status = Status.available
        var count = 0
        var limit = 0
        var more = false

        var value: ValueType {
            var fields: Object = [
                "id": .string(id), "parentID": .string(parentID), "level": .integer(level),
                "leadingInset": .integer((level - 1) * 16), "hasChildren": .bool(count > 0),
                "expanded": .bool(limit > 0), "label": .string(label.isEmpty ? "\"\"" : label), "type": .string(type),
                "summary": .string(summary), "status": .string(status.rawValue),
                "sourceLabel": .string(source), "role": .string(role)
            ]
            if let valueText { fields["valueText"] = .string(valueText) }
            return .object(fields)
        }

        func describing(_ value: ValueType) -> Row {
            var row = Row(id: id, label: label, parentID: parentID, level: level)
            switch value {
            case .object(let object):
                row.type = "object"
                row.count = object.count
                row.summary = "objekt · \(object.count) felt"
            case .list(let list):
                row.type = "list"
                row.count = list.count
                row.summary = "liste · \(list.count)"
            case .string(let text):
                // The wire enum has no Date case. Recognize full ISO timestamps for display only.
                row.type = isTimestamp(text) ? "date" : "string"
                row.valueText = text
            case .number(let number): row.type = "number"; row.valueText = String(number)
            case .integer(let number): row.type = "integer"; row.valueText = String(number)
            case .float(let number): row.type = "float"; row.valueText = String(number)
            case .bool(let flag): row.type = "bool"; row.valueText = String(flag)
            case .null: row.type = "null"; row.valueText = "null"
            case .data(let bytes): row.type = "data"; row.valueText = bytes.base64EncodedString()
            default:
                // Runtime-only ValueType variants have no JSON tree navigation contract.
                row.type = value.contractTypeName
                row.valueText = try? value.jsonString()
                if row.valueText == nil { return failed(.unavailable) }
            }
            if let text = row.valueText { row.summary = text.isEmpty ? "\"\"" : text }
            return row
        }

        func failed(_ status: Status) -> Row {
            Row(id: id, label: label, parentID: parentID, level: level, summary: status.message, status: status)
        }

        func children(of value: ValueType, limit: Int) -> [Row] {
            var result: [Row] = []
            switch value {
            case .object(let object):
                for name in object.keys.sorted().prefix(limit) {
                    guard let child = object[name] else { continue }
                    // Keep literal field names distinct from nested paths and list indices.
                    let quoted = name.isEmpty || name.contains(".") || name.contains("[") ||
                        name != name.trimmingCharacters(in: .whitespacesAndNewlines)
                    let suffix = quoted ? "[" + ((try? ValueType.string(name).jsonString()) ?? "\"\"") + "]" : "." + name
                    let row = Row(id: id + suffix, label: name, parentID: id, level: level + 1)
                    result.append(row.describing(child))
                }
            case .list(let list):
                for (index, child) in list.prefix(limit).enumerated() {
                    let suffix = "[\(index)]"
                    let row = Row(id: id + suffix, label: suffix, parentID: id, level: level + 1)
                    result.append(row.describing(child))
                }
            default: break
            }
            if count > limit {
                result.append(Row(id: id + "[+]", label: "Vis flere", parentID: id, level: level + 1,
                                  summary: "\(count - limit) til", more: true))
            }
            return result
        }
    }

    private func read(_ row: Row) async -> (row: Row, value: ValueType?) {
        do {
            guard let anchor else { throw KeypathStorageErrors.noStorage }
            // GeneralCell dispatches on the first dot-delimited component. For a
            // list root it routes "root.[0]" to root and resolves "[0]" there.
            // The existing parser has no quoted-object-key segment. In that
            // case read the nearest addressable parent and use the literal key
            // from the visible row, never a client-supplied path expression.
            var base = row
            var suffix: [Row] = []
            while base.id.contains("[\"") {
                guard let parent = rows.first(where: { $0.id == base.parentID }) else {
                    throw KeypathStorageErrors.notFound
                }
                suffix.append(base)
                base = parent
            }
            var path = base.id
            if let bracket = path.firstIndex(of: "["), !path[..<bracket].contains(".") {
                path.insert(".", at: bracket)
            }
            var value = try await anchor.get(keypath: path, requester: owner)
            for part in suffix.reversed() {
                switch value {
                case .object(let object):
                    guard let child = object[part.label] else { throw KeypathStorageErrors.notFound }
                    value = child
                case .list(let list):
                    guard let index = Int(part.label.dropFirst().dropLast()), list.indices.contains(index)
                    else { throw KeypathStorageErrors.notFound }
                    value = list[index]
                default: throw KeypathStorageErrors.notFound
                }
            }
            return (row.describing(value), value)
        } catch {
            return (row.failed(Self.failure(error)), nil)
        }
    }

    private var selectedID: String { ExploreContract.string(from: detail["keypath"]) ?? "" }

    private func apply(_ key: String, _ payload: ValueType) async throws {
        let input = ExploreContract.object(from: payload) ?? [:]
        switch key {
        case "search":
            guard case let .string(query) = payload else { throw KeypathStorageErrors.objectFailure }
            search = query
        case "selectTab":
            guard let id = ExploreContract.string(from: input["id"] ?? input["selectedValue"] ?? payload),
                  id == "fields" || id == "json" else { throw KeypathStorageErrors.objectFailure }
            tab = id
        case "expansionAction", "selectionAction":
            guard let id = ExploreContract.string(from: input["nodeID"]),
                  let index = rows.firstIndex(where: { $0.id == id }) else { throw KeypathStorageErrors.notFound }
            let node = rows[index]
            if node.more {
                guard let parent = rows.firstIndex(where: { $0.id == node.parentID }) else {
                    throw KeypathStorageErrors.notFound
                }
                await reload(parent, limit: rows[parent].limit + Self.pageSize)
            } else if key == "selectionAction" {
                await reload(index, limit: node.limit, select: true)
            } else if case let .bool(expanded)? = input["expanded"] {
                if expanded {
                    await reload(index, limit: Self.pageSize)
                } else {
                    rows[index].limit = 0
                    rows.removeSubrange(descendants(of: index))
                    clearMissingSelection()
                }
            } else { throw KeypathStorageErrors.objectFailure }
        default: throw KeypathStorageErrors.denied
        }
    }

    private func descendants(of index: Int) -> Range<Int> {
        let start = index + 1
        let end = rows[start...].firstIndex { $0.level <= rows[index].level } ?? rows.endIndex
        return start..<end
    }

    private func clearMissingSelection() {
        if !rows.contains(where: { $0.id == selectedID }) { detail = [:] }
    }

    /// Restore an open branch in parent-first order. A failed read removes
    /// the descendant rows, so their old selection or values cannot survive.
    private func reload(_ index: Int, limit: Int, select: Bool = false) async {
        let restore = rows[descendants(of: index)].filter { $0.limit > 0 || (!select && $0.id == selectedID) }
        await replace(index, limit: limit, select: select)
        for child in restore {
            if let position = rows.firstIndex(where: { $0.id == child.id }) {
                await replace(position, limit: child.limit, select: false)
            }
        }
        clearMissingSelection()
    }

    private func replace(_ index: Int, limit: Int, select: Bool) async {
        let range = descendants(of: index)
        let result = await read(rows[index])
        var node = result.row
        let value = result.value
        var children: [Row] = []
        if let value, limit > 0, node.count > 0 {
            node.limit = limit
            children = node.children(of: value, limit: limit)
        }
        rows[index] = node
        rows.replaceSubrange(range, with: children)
        if select || selectedID == node.id {
            await show(node, value: value)
        }
    }

    private func show(_ node: Row, value: ValueType?) async {
        detail = ExploreContract.object(from: node.value) ?? [:]
        detail["keypath"] = .string(node.id)
        detail["fields"] = .list([])
        guard let value else { return }
        do {
            detail["rawJSON"] = .string(try value.jsonString())
        } catch {
            detail["summary"] = .string("Verdien kan ikke vises som JSON.")
        }
        let limit = max(node.limit, Self.pageSize)
        let fields = node.children(of: value, limit: limit)
        detail["fields"] = .list(fields.prefix(limit).map(\.value))
        if node.count > limit {
            detail["summary"] = .string(node.summary + " · viser \(limit). Velg «Vis flere» i treet.")
        }
        if let authority = try? await anchor?.get(keypath: "entityAuthority", requester: owner),
           case let .object(metadata) = authority, let revision = ExploreContract.int(from: metadata["revision"]) {
            detail["revision"] = .integer(revision)
            detail["revisionLabel"] = .string("Revisjon \(revision)")
        }
    }

    private func refresh(_ path: String) async {
        await gate.enter()
        // A write may name an as-yet unseen child. Refresh its closest open
        // ancestor, and refresh a related selection even if it is collapsed.
        let selected = selectedID
        let target = rows.lastIndex { row in
            !row.more && (row.limit > 0 || row.id == selected) &&
                (path == row.id || path.hasPrefix(row.id + ".") || path.hasPrefix(row.id + "["))
        }
        if let target {
            let id = rows[target].id
            let ancestor = !selected.isEmpty && (id.hasPrefix(selected + ".") || id.hasPrefix(selected + "["))
            let start = ancestor ? (rows.firstIndex { $0.id == selected } ?? target) : target
            await reload(start, limit: rows[start].limit)
            publishChange()
        }
        await gate.leave()
    }

    private func snapshot() -> ValueType {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        var included = Set<String>()
        if !query.isEmpty {
            for row in rows.reversed() where included.contains(row.id) ||
                row.id.localizedCaseInsensitiveContains(query) || row.summary.localizedCaseInsensitiveContains(query) {
                included.insert(row.id)
                included.insert(row.parentID)
            }
        }
        let visible = rows.filter { query.isEmpty || included.contains($0.id) }
        return .object([
            "rows": .list(visible.map(\.value)), "search": .string(search),
            "notice": .string(visible.isEmpty && !query.isEmpty ? "Ingen treff i åpne data." : notice),
            "selectedID": .string(selectedID), "detail": .object(detail),
            "breadcrumb": .string(selectedID.isEmpty ? "Velg en rad" : selectedID.replacingOccurrences(of: ".", with: " › ")),
            "activeTab": .string(tab), "tabs": .list([
                .object(["id": .string("fields"), "title": .string("Felt")]),
                .object(["id": .string("json"), "title": .string("JSON")])
            ])
        ])
    }
}
