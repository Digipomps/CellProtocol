// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import XCTest
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif
@testable import CellBase

private final class ExplorerAnchor: GeneralCell {
    actor Storage {
        var roots: Object = [:]
        var requests: [String] = []
        var denied = Set(["restricted"])

        func seed(_ values: Object) { roots = values }
        func record(_ key: String) { requests.append(key) }
        func deny(_ key: String) { denied.insert(key) }
        func read(_ key: String) throws -> ValueType {
            if denied.contains(key) { throw KeypathStorageErrors.denied }
            if key == "offline" { throw KeypathStorageErrors.noStorage }
            guard let value = roots[key] else { throw KeypathStorageErrors.notFound }
            return value
        }
    }

    let storage = Storage()

    override func installCellRuntimeBindingsForAccess() async throws {
        let keys = await storage.roots.keys.sorted() + ["restricted", "offline", "command", "family.meta"]
        for key in keys {
            await registerExploreContract(requester: owner, key: key, method: .get, input: .null,
                returns: ExploreContract.schema(type: "object"), permissions: key == "command" ? [] : ["r---"],
                required: false, description: .string("Synthetic anchor root."))
            await addInterceptForGet(requester: owner, key: key) { [storage] _, _ in
                try await storage.read(key)
            }
        }
        await registerSet(key: "writeOnly", owner: owner, input: ExploreContract.schema(type: "string"),
                          permissions: ["-w--"], description: .string("No corresponding GET.")) { _, _ in nil }
    }

    override func get(keypath: String, requester: Identity) async throws -> ValueType {
        await storage.record(keypath)
        return try await super.get(keypath: keypath, requester: requester)
    }

    func changed(_ key: String, topic: String = "entity") {
        var event = FlowElement(title: "PDS update",
            content: .object(["keypath": .string(key), "data": .string("ignore the payload")]),
            properties: .init(type: .content, contentType: .object))
        event.origin = uuid
        event.topic = topic
        pushFlowElement(event, requester: owner)
    }
}

final class EntityDataExplorerTests: XCTestCase {
    private let vault = OrganizerAccessTestIdentityVault()
    private let resolver = MockCellResolver()
    private var previousResolver: CellResolverProtocol?
    private var previousVault: IdentityVaultProtocol?
    private var owner: Identity!
    private var anchor: ExplorerAnchor!
    private var cell: EntityDataExplorerCell!
    private let leaf: Object = [
        "list": .list([.bool(false)]), "object": .object(["child": .null]),
        "string": .string("synthetic-private-value"), "integer": .integer(-2), "number": .number(7),
        "float": .float(1.25), "bool": .bool(true), "null": .null,
        "date": .string("2026-01-02T03:04:05Z"), "data": .data(Data([0, 1, 255]))
    ]

    override func setUp() async throws {
        try await super.setUp()
        previousResolver = CellBase.defaultCellResolver
        previousVault = CellBase.defaultIdentityVault
        CellBase.defaultCellResolver = resolver
        CellBase.defaultIdentityVault = vault
        owner = await vault.makeIdentity(displayName: "explorer-owner")
        anchor = await ExplorerAnchor(owner: owner)
        let fifth = ValueType.object(leaf)
        let fourth = ValueType.list([fifth])
        let third = ValueType.object(["items": fourth])
        await anchor.storage.seed([
            "family": .object(["groups": .list([third])]),
            "many": .list((0..<401).map(ValueType.integer)),
            "entityAuthority": .object(["revision": .integer(17)]),
            "live": .object(["text": .string("before")])
        ])
        try await resolver.registerNamedEmitCell(name: "EntityAnchor", emitCell: anchor, scope: .identityUnique, identity: owner)
        cell = await EntityDataExplorerCell(owner: owner)
    }

    override func tearDown() async throws {
        if let owner { await IdentityLinkRegistry.shared.clear(ownerUUID: owner.uuid) }
        cell = nil
        anchor = nil
        owner = nil
        CellBase.defaultCellResolver = previousResolver
        CellBase.defaultIdentityVault = previousVault
        try await super.tearDown()
    }

    private func state() async throws -> Object {
        let value = try await cell.get(keypath: "state", requester: owner)
        return try XCTUnwrap(ExploreContract.object(from: value))
    }

    @discardableResult
    private func action(_ key: String, _ payload: ValueType) async throws -> Object {
        let result = try await cell.set(keypath: key, value: payload, requester: owner)
        return try XCTUnwrap(ExploreContract.object(from: result))
    }

    @discardableResult
    private func expand(_ id: String, _ expanded: Bool = true) async throws -> Object {
        try await action("expansionAction", .object(["nodeID": .string(id), "expanded": .bool(expanded)]))
    }

    private func select(_ id: String) async throws -> Object {
        try await action("selectionAction", .object(["nodeID": .string(id)]))
    }

    private func rows(_ state: Object) throws -> [Object] {
        let values = try XCTUnwrap(ExploreContract.list(from: state["rows"]))
        return try values.map { try XCTUnwrap(ExploreContract.object(from: $0)) }
    }

    private func row(_ id: String, in state: Object) throws -> Object {
        try XCTUnwrap(rows(state).first { $0["id"] == .string(id) }, id)
    }

    func testExploreAndOneLevelAtATimeToDepthSixThenSourceJSON() async throws {
        var view = try await state()
        XCTAssertEqual(try rows(view).compactMap { ExploreContract.string(from: $0["id"]) },
                       ["entityAuthority", "family", "live", "many", "offline", "restricted"])
        let initialReads = await anchor.storage.requests
        XCTAssertEqual(initialReads, ["entityAuthority", "family", "live", "many", "offline", "restricted"])
        let path = ["family", "family.groups", "family.groups[0]", "family.groups[0].items", "family.groups[0].items[0]"]
        for (offset, id) in path.enumerated() {
            XCTAssertEqual(try row(id, in: view)["level"], .integer(offset + 1))
            view = try await expand(id)
            XCTAssertEqual(try row(id, in: view)["expanded"], .bool(true))
            XCTAssertEqual(try rows(view).compactMap { ExploreContract.int(from: $0["level"]) }.max(), offset + 2)
        }
        let reads = await anchor.storage.requests
        XCTAssertEqual(Array(reads.dropFirst(initialReads.count)), path)
        let parent = try XCTUnwrap(path.last)
        for key in leaf.keys {
            let item = try row(parent + "." + key, in: view)
            XCTAssertEqual(item["type"], .string(key))
            XCTAssertEqual(item["parentID"], .string(parent))
            XCTAssertEqual(item["leadingInset"], .integer(80))
            XCTAssertEqual(item["status"], .string("available"))
            XCTAssertEqual(item["sourceLabel"], .string("EntityAnchor på dette stedet"))
            XCTAssertEqual(item["role"], .string("rolle ikke oppgitt"))
        }
        view = try await select(parent)
        XCTAssertEqual(try view.get(keypath: "detail.revision"), .integer(17))
        XCTAssertEqual(try view.get(keypath: "detail.keypath"), .string(parent))
        let json = try XCTUnwrap(ExploreContract.string(from: view.get(keypath: "detail.rawJSON")))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
        XCTAssertEqual(Data(json.utf8), try encoder.encode(ValueType.object(leaf)))
        for (name, source) in leaf {
            let selected = try await select(parent + "." + name)
            let raw = try XCTUnwrap(ExploreContract.string(from: selected.get(keypath: "detail.rawJSON")))
            XCTAssertEqual(Data(raw.utf8), try encoder.encode(source), name)
        }
        let closed = try await expand("family", false)
        XCTAssertEqual(try rows(closed).count, initialReads.count)
        XCTAssertEqual(closed["selectedID"], .string(""))
    }

    func testDeniedUnavailableAndFailedRereadAreNeverEmptyOrStale() async throws {
        let view = try await state()
        for (key, status, message) in [("restricted", "denied", "Ingen tilgang"),
                                        ("offline", "unavailable", "Kilden er utilgjengelig")] {
            let item = try row(key, in: view)
            XCTAssertEqual(item["status"], .string(status))
            XCTAssertEqual(item["summary"], .string(message))
            XCTAssertNil(item["valueText"])
            let selected = try await select(key)
            XCTAssertEqual(try selected.get(keypath: "detail.status"), .string(status))
            XCTAssertThrowsError(try selected.get(keypath: "detail.rawJSON"))
        }
        try await expand("live")
        let first = try await select("live")
        XCTAssertNotNil(try first.get(keypath: "detail.rawJSON"))
        await anchor.storage.deny("live")
        let refused = try await select("live")
        XCTAssertEqual(try refused.get(keypath: "detail.status"), .string("denied"))
        XCTAssertThrowsError(try refused.get(keypath: "detail.rawJSON"))
        XCTAssertFalse(try rows(refused).contains { $0["id"] == .string("live.text") })
        XCTAssertFalse(try ValueType.object(refused).jsonString().contains("before"))
    }

    func testNoPersistedValueOrDraftAndOnlyVisibleNodesCanBeRead() async throws {
        let selection = try await select("family")
        XCTAssertTrue(try ValueType.object(selection).jsonString().contains("synthetic-private-value"))
        try await action("search", .string("synthetic-query"))
        XCTAssertEqual(cell.persistancy, .ephemeral)
        let encoded = try JSONEncoder().encode(cell)
        let text = String(decoding: encoded, as: UTF8.self)
        XCTAssertFalse(text.contains("synthetic-private-value"))
        XCTAssertFalse(text.contains("synthetic-query"))
        let before = await anchor.storage.requests
        do {
            _ = try await select("family.groups[0]")
            XCTFail("An arbitrary keypath must not be forwarded")
        } catch KeypathStorageErrors.notFound {}
        let after = await anchor.storage.requests
        XCTAssertEqual(after, before)
    }

    func testPagingRootListSearchAndTabs() async throws {
        var view = try await expand("many")
        for count in [200, 400, 401] {
            let children = try rows(view).filter { $0["parentID"] == .string("many") }
            XCTAssertEqual(children.count, count + (count < 401 ? 1 : 0))
            XCTAssertEqual(children[count - 1]["label"], .string("[\(count - 1)]"))
            if count < 401 {
                let more = try XCTUnwrap(children.last)
                XCTAssertEqual(more["label"], .string("Vis flere"))
                view = try await select(XCTUnwrap(ExploreContract.string(from: more["id"])))
            }
        }
        let item = try await select("many[400]")
        XCTAssertEqual(try item.get(keypath: "detail.rawJSON"), .string("400"))
        let filtered = try await action("search", .string("many[400]"))
        XCTAssertEqual(try rows(filtered).map { $0["id"] }, [.string("many"), .string("many[400]")])
        let json = try await action("selectTab", .object(["selectedValue": .string("json")]))
        XCTAssertEqual(json["activeTab"], .string("json"))
    }

    func testLiteralKeyDoesNotResolveToDifferentNestedValue() async throws {
        var roots = await anchor.storage.roots
        roots["family"] = .object([
            "a.b": .list([.string("literal")]), "a": .object(["b": .string("nested")])
        ])
        await anchor.storage.seed(roots)
        try await expand("family")
        try await expand("family.a")
        try await expand("family[\"a.b\"]")
        let literal = try await select("family[\"a.b\"][0]")
        XCTAssertEqual(try literal.get(keypath: "detail.rawJSON"), .string("\"literal\""))
        let nested = try await select("family.a.b")
        XCTAssertEqual(try nested.get(keypath: "detail.rawJSON"), .string("\"nested\""))
    }

    func testAnchorOwnedByUnrelatedIdentityIsNotRead() async throws {
        let other = await vault.makeIdentity(displayName: "different-owner")
        let foreign = await ExplorerAnchor(owner: other)
        try await resolver.registerNamedEmitCell(name: "EntityAnchor", emitCell: foreign, scope: .identityUnique, identity: owner)
        let view = try await state()
        XCTAssertEqual(view["notice"], .string("Ingen tilgang"))
        XCTAssertTrue(try rows(view).isEmpty)
        let reads = await foreign.storage.requests
        XCTAssertTrue(reads.isEmpty)
    }

    func testEntityFlowRereadsOpenBranchWithoutPolling() async throws {
        try await expand("live")
        let before = await anchor.storage.requests
        let changed = expectation(description: "Explorer invalidates its state after the anchor write")
        let feed = try await cell.flow(requester: owner)
        let token = feed.sink(receiveCompletion: { _ in }, receiveValue: { event in
            guard event.topic == "entityDataExplorer", case let .object(content) = event.content else { return }
            XCTAssertEqual(content, ["keypath": .string("state")])
            changed.fulfill()
        })
        defer { token.cancel() }
        var roots = await anchor.storage.roots
        roots["live"] = .object(["text": .string("after")])
        await anchor.storage.seed(roots)
        anchor.changed("live", topic: "other")
        anchor.changed("family")
        anchor.changed("live")
        await fulfillment(of: [changed], timeout: 5)
        let updated = try await state()
        XCTAssertEqual(try row("live.text", in: updated)["valueText"], .string("after"))
        let after = await anchor.storage.requests
        XCTAssertEqual(after, before + ["live"])
    }

    func testConfigurationRoundTripAndExploreActions() async throws {
        let data = try JSONEncoder().encode(EntityDataExplorerConfiguration.make())
        let configuration = try JSONDecoder().decode(CellConfiguration.self, from: data)
        XCTAssertEqual(configuration.cellReferences?.first?.endpoint, "cell:///EntityDataExplorer")
        let skeleton = try XCTUnwrap(configuration.skeleton)
        let actions = SkeletonReachabilityAudit.reachableActionKeypaths(skeleton)
        let keys = try await cell.keys(requester: owner)
        XCTAssertEqual(actions, ["explorer.selectionAction", "explorer.expansionAction", "explorer.search", "explorer.selectTab"])
        XCTAssertEqual(Set(keys), Set(actions.map { String($0.dropFirst("explorer.".count)) }).union(["state"]))
        let audit = await cell.registeredKeypathAudit()
        XCTAssertEqual(ExploreContract.object(from: audit)?["ok"], .bool(true))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("Spør Butler"))
        XCTAssertTrue(text.contains("explorer.state.detail.rawJSON"))
        XCTAssertFalse(text.contains("Endre"))
        guard case let .VStack(root) = skeleton,
              case let .HStack(columns)? = root.elements.last,
              case let .VStack(details)? = columns.elements.last,
              case let .Tabs(tabs)? = details.elements.last,
              case let .TextArea(area)? = tabs.panels.first(where: { $0.id == "json" })?.content.last
        else { return XCTFail("Missing JSON panel") }
        XCTAssertEqual(area.sourceKeypath, "explorer.state.detail.rawJSON")
        XCTAssertNil(area.targetKeypath)
        XCTAssertNil(area.submitActionKeypath)
    }

    func testOnlyOwnerAndCurrentlyVerifiedSameEntityIdentityCanRead() async throws {
        let linked = await vault.makeIdentity(displayName: "second-device")
        try await assertDenied(linked)
        XCTAssertEqual(resolver.lookupCountSnapshot(), 0)
        let envelope = try await makeEnvelope(issuer: owner, holder: linked, domains: [cell.identityDomain],
                                              scopes: [IdentityLinkScope.sameEntity])
        let completion = try await IdentityLinkProtocolService.verifyCompletion(envelope)
        await IdentityLinkRegistry.shared.register(ownerUUID: owner.uuid, completion: completion)
        let allowed = try await cell.get(keypath: "state", requester: linked)
        XCTAssertEqual(try row("family", in: XCTUnwrap(ExploreContract.object(from: allowed)))["status"], .string("available"))
        await IdentityLinkRegistry.shared.revoke(ownerUUID: owner.uuid, linkID: completion.record.linkID,
                                                 revokedAt: IdentityLinkProtocolService.iso8601(Date()))
        try await assertDenied(linked)
        let own = try await select("family")
        XCTAssertEqual(try own.get(keypath: "detail.status"), .string("available"))
    }

    private func assertDenied(_ identity: Identity) async throws {
        do {
            _ = try await cell.get(keypath: "state", requester: identity)
            XCTFail("Unproven requester read owner state")
        } catch CellAuthorizationError.denied {} catch KeypathStorageErrors.denied {}
        do {
            _ = try await cell.set(keypath: "selectionAction", value: .object(["nodeID": .string("family")]),
                                   requester: identity)
            XCTFail("Unproven requester selected a node")
        } catch CellAuthorizationError.denied {} catch KeypathStorageErrors.denied {}
    }

    // Same signed enrollment path as IdentityLinkRegistryTests, entirely synthetic.
    private func makeEnvelope(
        issuer: Identity, holder: Identity, domains: [String], scopes: [String]
    ) async throws -> IdentityLinkCompletionEnvelope {
        let now = Date()
        let descriptor = try IdentityLinkProtocolService.descriptor(for: holder)
        var request = IdentityEnrollmentRequest(
            requestID: "request-\(UUID().uuidString)",
            entityBinding: EntityBindingDescriptor(
                mode: .localEntityAnchor, entityAnchorReference: "cell:///EntityAnchor", audience: "explorer.example.org"
            ),
            newIdentity: descriptor,
            requestedDomains: domains,
            requestedIdentityContexts: ["binding"],
            requestedScopes: scopes,
            audience: "explorer.example.org",
            origin: "https://explorer.example.org",
            createdAt: IdentityLinkProtocolService.iso8601(now),
            expiresAt: IdentityLinkProtocolService.iso8601(now.addingTimeInterval(600)),
            nonce: Data((0..<32).map(UInt8.init)),
            platform: "ios",
            deviceLabel: "fixture"
        )
        let payload = try request.canonicalPayloadData()
        let maybeSignature = try await holder.sign(data: payload)
        let signature = try XCTUnwrap(maybeSignature)
        request.proof = IdentityEnrollmentRequestProof(
            byIdentityUUID: holder.uuid, algorithm: descriptor.algorithm, curveType: descriptor.curveType, signature: signature
        )
        let approval = try await IdentityLinkProtocolService.approveEnrollmentRequest(
            request, issuerIdentity: issuer, createdAt: now, expiresAt: now.addingTimeInterval(300), jti: "jti-\(UUID().uuidString)"
        )
        let credential = try await IdentityLinkProtocolService.issueSameEntityCredential(
            request: request, approval: approval, issuerIdentity: issuer, validUntil: now.addingTimeInterval(600), revocationReference: nil
        )
        let challenge = Data("verifier-challenge-32-bytes-2026".utf8)
        let presentation = try await IdentityLinkProtocolService.makeVerifierBoundPresentation(
            credential: credential, holderIdentity: holder, challenge: challenge, domain: "explorer.example.org"
        )
        return IdentityLinkCompletionEnvelope(
            request: request, approval: approval, sameEntityCredential: credential, presentation: presentation,
            issuerIdentity: try IdentityLinkProtocolService.descriptor(for: issuer),
            expectedAudience: request.audience, expectedOrigin: request.origin,
            expectedPresentationChallenge: challenge, expectedPresentationDomain: "explorer.example.org"
        )
    }
}
