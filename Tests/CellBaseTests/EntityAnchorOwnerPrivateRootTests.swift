// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

#if os(macOS)
import XCTest
@testable import CellBase
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

// PDD chat-opplysninger-til-entitet, AP1 (T-E1, the anchor's part of T-C3).
// The root `memory` belongs to the owner alone: an Agreement on `person` does
// not open it, no write publishes the value, and a deleted value is gone from
// the anchor's files. Every test runs against both anchors.
final class EntityAnchorOwnerPrivateRootTests: XCTestCase {
    private static let secret = "hytta-7f3a91"
    private var previousVault: IdentityVaultProtocol?
    private var previousDocumentRoot: String?
    private var previousResolver: CellResolverProtocol?
    private var previousKey: Data?
    private var previousDebug = false
    private var root: URL!

    override func setUp() async throws {
        previousVault = CellBase.defaultIdentityVault
        previousDocumentRoot = CellBase.documentRootPath
        previousResolver = CellBase.defaultCellResolver
        previousKey = CellBase.persistedCellMasterKey
        previousDebug = CellBase.debugValidateAccessForEverything
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("entity-owner-private-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        CellBase.documentRootPath = root.path
        CellBase.persistedCellMasterKey = Data(repeating: 0x5a, count: 32)
        CellBase.defaultCellResolver = MockCellResolver()
        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.debugValidateAccessForEverything = false
    }

    override func tearDown() async throws {
        CellBase.defaultIdentityVault = previousVault
        CellBase.documentRootPath = previousDocumentRoot
        CellBase.defaultCellResolver = previousResolver
        CellBase.persistedCellMasterKey = previousKey
        CellBase.debugValidateAccessForEverything = previousDebug
        try? FileManager.default.removeItem(at: root)
    }

    private enum Scaffold: String, CaseIterable {
        case local = "CellApple"
        case cloud = "CellVapor"

        func anchor(owner: Identity) async -> GeneralCell {
            switch self {
            case .local: return await AppleEntityAnchorCell(owner: owner)
            case .cloud: return await VaporEntityAnchorCell(owner: owner)
            }
        }

        func restart(_ anchor: GeneralCell) throws -> GeneralCell {
            let snapshot = try JSONEncoder().encode(anchor)
            switch self {
            case .local: return try JSONDecoder().decode(AppleEntityAnchorCell.self, from: snapshot)
            case .cloud: return try JSONDecoder().decode(VaporEntityAnchorCell.self, from: snapshot)
            }
        }
    }

    func testOnlyTheOwnerReadsMemoryAlsoUnderAnAgreementOnPerson() async throws {
        for scaffold in Scaffold.allCases {
            let tag = scaffold.rawValue
            let a = await SimulatedEntity.make("A-\(tag)")
            let b = await SimulatedEntity.make("B-\(tag)")
            let anchor = await scaffold.anchor(owner: a.owner)
            _ = try await anchor.set(keypath: "identityLinks.genesis", value: .string("onboarding"), requester: a.owner)
            _ = try await anchor.set(keypath: "person.nickname", value: .string("Ada"), requester: a.owner)
            let feed = try await Feed(anchor: anchor, owner: a.owner)
            let written = try await feed.persist(Self.secret)
            XCTAssertNotEqual(written["status"], .string("failed"), "\(tag) \(written)")

            let ownerView = try await anchor.get(keypath: "memory.chat.text", requester: a.owner)
            XCTAssertEqual(ownerView, .string(Self.secret), tag)

            let agreement = Agreement(owner: a.owner)
            agreement.grants = [Grant("person", keypath: "person", permission: "rw--")]
            let signed = await anchor.addAgreement(agreement, for: b.owner, authorizedBy: a.owner)
            XCTAssertEqual(signed, .signed, tag)
            let nickname = try await anchor.get(keypath: "person.nickname", requester: b.owner)
            XCTAssertEqual(nickname, .string("Ada"), "\(tag): the agreement must work for this test to mean anything")
            for keypath in ["memory", "memory.chat", "memory.chat.text"] {
                let refused = await refuses { _ = try await anchor.get(keypath: keypath, requester: b.owner) }
                XCTAssertTrue(refused, "\(tag): B read \(keypath)")
            }
            // The whole of person, which is what the agreement opens, does not carry it.
            let person = try await anchor.get(keypath: "person", requester: b.owner)
            let personJSON = String(decoding: try JSONEncoder().encode(person), as: UTF8.self)
            XCTAssertFalse(personJSON.contains(Self.secret), tag)
            XCTAssertFalse(anchor.agreementTemplate.grants.contains { EntityTemplateRoots.isOwnerPrivate($0.keypath) },
                           "\(tag): an agreement made from the template would open memory")
        }
    }

    func testDirectWritesAndSignedCommitsAreRefused() async throws {
        for scaffold in Scaffold.allCases {
            let tag = scaffold.rawValue
            let a = await SimulatedEntity.make("A-\(tag)")
            let anchor = await scaffold.anchor(owner: a.owner)
            _ = try await anchor.set(keypath: "identityLinks.genesis", value: .string("onboarding"), requester: a.owner)
            let refused = await refuses {
                _ = try await anchor.set(keypath: "memory.chat", value: .string(Self.secret), requester: a.owner)
            }
            XCTAssertTrue(refused, "\(tag): a direct set publishes the value")
        }
        var envelope = EntityBatchPersistEnvelope(schema: "haven.owner-memory.document.v0", mutations: [
            .init(keypath: "memory.chat", value: .string(Self.secret))
        ])
        XCTAssertNoThrow(try EntityTemplateRoots.rejectJournaledOwnerPrivateData(envelope))
        let a = await SimulatedEntity.make("signer")
        envelope.commitRequest = try await EntityAuthorityCommitRequest.signed(
            envelope: envelope, mutationID: "m1", epoch: 1, expectedRevision: 0, expectedPreviousHash: nil,
            requester: a.owner, purposeRef: "purpose://preference.owner-controlled")
        XCTAssertThrowsError(try EntityTemplateRoots.rejectJournaledOwnerPrivateData(envelope))
    }

    func testDeletedValueIsGoneFromFlowTraceAndFiles() async throws {
        for scaffold in Scaffold.allCases {
            let tag = scaffold.rawValue
            let a = await SimulatedEntity.make("A-\(tag)")
            let anchor = await scaffold.anchor(owner: a.owner)
            _ = try await anchor.set(keypath: "identityLinks.genesis", value: .string("onboarding"), requester: a.owner)
            let feed = try await Feed(anchor: anchor, owner: a.owner)
            _ = try await feed.persist(Self.secret)
            let restarted = try scaffold.restart(anchor)
            let kept = try await restarted.get(keypath: "memory.chat.text", requester: a.owner)
            XCTAssertEqual(kept, .string(Self.secret), "\(tag): survives a restart")
            _ = try await feed.persist("tom")

            let trace = try await anchor.get(keypath: EntityChangeTrace.rootKeypath, requester: a.owner)
            XCTAssertEqual(EntityChangeTrace.entries(in: trace).count, 2, tag)
            let traceJSON = String(decoding: try JSONEncoder().encode(trace), as: UTF8.self)
            XCTAssertFalse(traceJSON.contains(Self.secret), tag)
            XCTAssertFalse(feed.published().contains(Self.secret), "\(tag): the value was published on the flow")
            let snapshot = String(decoding: try JSONEncoder().encode(anchor), as: UTF8.self)
            XCTAssertFalse(snapshot.contains(Self.secret), tag)
            let reloaded = try scaffold.restart(anchor)
            let after = try await reloaded.get(keypath: "memory.chat.text", requester: a.owner)
            XCTAssertEqual(after, .string("tom"), tag)
        }
        // Whatever is stored in clear text. Encrypted files are covered by the reads above.
        for case let file as URL in FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil) ?? .init() {
            guard let data = try? Data(contentsOf: file) else { continue }
            XCTAssertNil(data.range(of: Data(Self.secret.utf8)), file.lastPathComponent)
        }
    }

    private func refuses(_ body: () async throws -> Void) async -> Bool {
        do { try await body(); return false } catch { return true }
    }

    /// The batchPersist route: a flow element in, one answer out.
    private final class Feed {
        private let source: FlowElementPusherCell
        private let lock = NSLock()
        private var log = ""
        private var responses = AsyncStream<Object>.makeStream()
        private var subscription: AnyCancellable?

        init(anchor: GeneralCell, owner: Identity) async throws {
            source = FlowElementPusherCell(owner: owner)
            let continuation = responses.continuation
            subscription = try await anchor.flow(requester: owner).sink(receiveCompletion: { _ in }, receiveValue: { [weak self] element in
                self?.record(element)
                guard case let .object(response) = element.content, response["correlationId"] != nil else { return }
                continuation.yield(response)
            })
            _ = try await anchor.attach(emitter: source, label: "entity-input", requester: owner)
            try await anchor.absorbFlow(label: "entity-input", requester: owner)
        }

        private func record(_ element: FlowElement) {
            // The input echoed on the owner's own feed is not what the anchor publishes.
            guard element.title != "entity-turn" else { return }
            let text = (try? JSONEncoder().encode(element)).map { String(decoding: $0, as: UTF8.self) } ?? "\(element)"
            lock.lock(); log += text; lock.unlock()
        }

        func published() -> String { lock.lock(); defer { lock.unlock() }; return log }

        func persist(_ text: String) async throws -> Object {
            let id = UUID().uuidString
            var envelope = EntityBatchPersistEnvelope(schema: "haven.owner-memory.document.v0", mutations: [
                .init(keypath: "memory", value: .object(["chat": .object(["text": .string(text)])]))
            ])
            envelope.metadata["purposeRef"] = .string("purpose://preference.owner-controlled")
            source.feedPublisher.send(FlowElement(title: "entity-turn", content: .object([
                "operation": .string(EntityBatchPersistEnvelope.operation),
                "correlationId": .string(id),
                "envelope": .object(envelope.objectValue())
            ]), properties: .init(type: .content, contentType: .object)))
            for await response in responses.stream where response["correlationId"] == .string(id) && response["status"] != nil {
                return response
            }
            throw CancellationError()
        }
    }
}
#endif
