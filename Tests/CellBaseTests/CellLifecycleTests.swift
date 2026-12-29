// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import XCTest
@testable import CellBase

#if canImport(CellVapor)
import CellVapor
#if canImport(Combine)
import Combine
#else
import OpenCombine
#endif

private actor LifecycleEventRecorder {
    private var events: [CellLifecycleEvent] = []
    private var memoryExpiryExtensionSeconds: TimeInterval?
    private var usedMemoryExpiryExtension = false
    private var deletePersistedDataOnExpiry = false

    func setMemoryExpiryExtension(_ seconds: TimeInterval?) {
        memoryExpiryExtensionSeconds = seconds
        usedMemoryExpiryExtension = false
    }

    func setDeletePersistedDataOnExpiry(_ enabled: Bool) {
        deletePersistedDataOnExpiry = enabled
    }

    func handle(event: CellLifecycleEvent) -> CellLifecycleEventResponse {
        events.append(event)

        if event.type == .memoryTTLExpired,
           let seconds = memoryExpiryExtensionSeconds,
           !usedMemoryExpiryExtension {
            usedMemoryExpiryExtension = true
            return .extendMemoryTTL(seconds)
        }
        if event.type == .persistedDataTTLExpired, deletePersistedDataOnExpiry {
            return .deletePersistedData
        }
        return .useDefaultAction
    }

    func hasEvent(type: CellLifecycleEventType, uuid: String) -> Bool {
        events.contains(where: { $0.type == type && $0.uuid == uuid })
    }

    func eventCount(type: CellLifecycleEventType, uuid: String) -> Int {
        events.filter { $0.type == type && $0.uuid == uuid }.count
    }

    func hasActionRequiredEvent(type: CellLifecycleEventType, uuid: String) -> Bool {
        events.contains {
            $0.type == type &&
            $0.uuid == uuid &&
            $0.requiresAction == true &&
            $0.availableResponses?.contains("extendPersistedDataTTL") == true &&
            $0.availableResponses?.contains("deletePersistedData") == true &&
            $0.availableResponses?.contains("ignore") == true
        }
    }
}

private actor LifecycleFlowRecorder {
    private var lifecycleEvents: [(typeRawValue: String, uuid: String)] = []

    func append(_ flowElement: FlowElement) {
        guard flowElement.topic == "lifecycle",
              case .object(let payload) = flowElement.content,
              case .string(let typeRawValue)? = payload["type"],
              case .string(let uuid)? = payload["uuid"] else {
            return
        }

        lifecycleEvents.append((typeRawValue: typeRawValue, uuid: uuid))
    }

    func hasEvent(type: CellLifecycleEventType, uuid: String) -> Bool {
        lifecycleEvents.contains { $0.typeRawValue == type.rawValue && $0.uuid == uuid }
    }
}

private final class LifecycleResponder: CellLifecycleEventResponder {
    let recorder = LifecycleEventRecorder()

    func resolver(_ resolver: CellResolver, didReceive event: CellLifecycleEvent) async -> CellLifecycleEventResponse {
        await recorder.handle(event: event)
    }
}

private final class DurableSnapshotProbeCell: GeneralCell {
    enum CodingKeys: CodingKey {
        case value
    }

    var value: Int

    required init(owner: Identity) async {
        value = 0
        await super.init(owner: owner)
    }

    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        value = try container.decode(Int.self, forKey: .value)
        try super.init(from: decoder)
    }

    override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(value, forKey: .value)
    }
}

final class CellLifecycleTests: XCTestCase {
    private var previousVault: IdentityVaultProtocol?
    private var previousResolver: CellResolverProtocol?
    private var previousDocumentRoot: String?
    private var previousTypedUtility: TypedCellProtocol?
    private var previousResolverTypedUtility: TypedCellUtility?
    private var previousHome: String?

    override func setUp() {
        super.setUp()
        previousVault = CellBase.defaultIdentityVault
        previousResolver = CellBase.defaultCellResolver
        previousDocumentRoot = CellBase.documentRootPath
        previousTypedUtility = CellBase.typedCellUtility
        previousResolverTypedUtility = CellResolver.sharedInstance.tcUtility
        previousHome = ProcessInfo.processInfo.environment["HOME"]

        CellBase.defaultIdentityVault = MockIdentityVault()
        CellBase.defaultCellResolver = CellResolver.sharedInstance
        CellResolver.sharedInstance.lifecycleSweepInterval = 0.05
        CellResolver.sharedInstance.setCellLifecycleEventResponder(nil)
    }

    override func tearDown() {
        CellResolver.sharedInstance.setCellLifecycleEventResponder(nil)
        CellBase.defaultIdentityVault = previousVault
        CellBase.defaultCellResolver = previousResolver
        CellBase.documentRootPath = previousDocumentRoot
        CellBase.typedCellUtility = previousTypedUtility
        CellResolver.sharedInstance.tcUtility = previousResolverTypedUtility
        if let previousHome {
            setenv("HOME", previousHome, 1)
        } else {
            unsetenv("HOME")
        }
        super.tearDown()
    }

    func testMemoryTTLWarningAndExpiryEventsAreEmitted() async throws {
        let resolver = CellResolver.sharedInstance
        let responder = LifecycleResponder()
        resolver.setCellLifecycleEventResponder(responder)

        // A Cell first swept after its expiry gets no warning, so the warning
        // window must be longer than a stall on a busy test machine.
        let policy = CellLifecyclePolicy(
            memoryTTL: 3.0,
            warningLeadTime: 2.9,
            persistedDataTTL: nil,
            memoryExpiryAction: .notifyOnly
        )

        let name = "TTL-Warn-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "private",
            lifecyclePolicy: policy,
            type: GeneralCell.self
        )

        let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
        let cell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)

        let gotWarning = await waitUntil(timeout: 10.0) {
            await responder.recorder.hasEvent(type: .memoryTTLWarning, uuid: cell.uuid)
        }
        let gotExpiry = await waitUntil(timeout: 10.0) {
            await responder.recorder.hasEvent(type: .memoryTTLExpired, uuid: cell.uuid)
        }

        XCTAssertTrue(gotWarning)
        XCTAssertTrue(gotExpiry)
    }

    /// The short warning window, with a controlled clock.
    func testMemoryWarningComesInsideItsWindowAndNotAfterExpiry() async {
        let start = Date(timeIntervalSince1970: 1_000)
        func tracker() async -> ResolverLifecycleTracker {
            let tracker = ResolverLifecycleTracker()
            await tracker.trackCell(
                uuid: "cell", endpoint: nil, identityUUID: nil, persistancy: .ephemeral, cellTypeName: "GeneralCell",
                alertRecipientIdentityUUIDs: [], deleteIfUnfunded: false, fundedUntilTick: nil, fundingEnforced: false,
                policy: CellLifecyclePolicy(memoryTTL: 0.25, warningLeadTime: 0.15, persistedDataTTL: nil,
                                            memoryExpiryAction: .notifyOnly),
                now: start
            )
            return tracker
        }
        func due(_ tracker: ResolverLifecycleTracker, after seconds: TimeInterval) async -> [String] {
            await tracker.dueEvents(now: start.addingTimeInterval(seconds)).map {
                switch $0 {
                case .memoryWarning: return "warning"
                case .memoryExpired: return "expired"
                default: return "other"
                }
            }
        }
        let swept = await tracker()
        for (seconds, expected) in [(0.05, []), (0.15, ["warning"]), (0.2, []), (0.25, ["expired"]), (0.3, [])] {
            let events = await due(swept, after: seconds)
            XCTAssertEqual(events, expected, "after \(seconds) s")
        }
        let sweptLate = await tracker()
        let events = await due(sweptLate, after: 0.3)
        XCTAssertEqual(events, ["expired"])
    }

    func testMemoryTTLCanBeExtendedFromLifecycleResponse() async throws {
        let resolver = CellResolver.sharedInstance
        let responder = LifecycleResponder()
        await responder.recorder.setMemoryExpiryExtension(0.40)
        resolver.setCellLifecycleEventResponder(responder)

        let policy = CellLifecyclePolicy(
            memoryTTL: 0.20,
            warningLeadTime: 0,
            persistedDataTTL: nil,
            memoryExpiryAction: .unloadFromMemory
        )

        let name = "TTL-Extend-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: "private",
            lifecyclePolicy: policy,
            type: GeneralCell.self
        )

        let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
        let first = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)

        let sawFirstExpiry = await waitUntil(timeout: 2.0) {
            await responder.recorder.hasEvent(type: .memoryTTLExpired, uuid: first.uuid)
        }
        XCTAssertTrue(sawFirstExpiry)

        let second = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)
        XCTAssertEqual(first.uuid, second.uuid)

        let sawSecondExpiry = await waitUntil(timeout: 2.0) {
            await responder.recorder.eventCount(type: .memoryTTLExpired, uuid: first.uuid) >= 2
        }
        XCTAssertTrue(sawSecondExpiry)

        let third = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)
        XCTAssertNotEqual(first.uuid, third.uuid)
    }

    func testPersistAndUnloadReloadsSameUUIDFromStorage() async throws {
        let resolver = CellResolver.sharedInstance
        let responder = LifecycleResponder()
        resolver.setCellLifecycleEventResponder(responder)

        try await withTempPersistenceContext { _ in
            let policy = CellLifecyclePolicy(
                memoryTTL: 0.20,
                warningLeadTime: 0,
                persistedDataTTL: 5.0,
                memoryExpiryAction: .persistAndUnload
            )

            let name = "TTL-Persist-\(UUID().uuidString)"
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: .persistant,
                identityDomain: "private",
                lifecyclePolicy: policy,
                type: GeneralCell.self
            )

            let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
            let first = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)

            let sawExpiry = await waitUntil(timeout: 2.0) {
                await responder.recorder.hasEvent(type: .memoryTTLExpired, uuid: first.uuid)
            }
            XCTAssertTrue(sawExpiry)
            // The responder records the notification before returning the
            // action. Wait for actual eviction, not merely that notification,
            // before asking the resolver to reload the persisted instance.
            let wasUnloaded = await waitUntil(timeout: 2.0) {
                await resolver.auditor.loadCellInstance(forUUID: first.uuid) == nil
            }
            XCTAssertTrue(wasUnloaded, "persistAndUnload must evict the live instance")

            let second = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)
            XCTAssertEqual(first.uuid, second.uuid)
            XCTAssertFalse(second as AnyObject === first as AnyObject)
        }
    }

    func testExplicitPersistentSnapshotWritesCurrentStateWithoutWaitingForEviction() async throws {
        let resolver = CellResolver.sharedInstance

        try await withTempPersistenceContext { _ in
            let name = "Durable-Snapshot-\(UUID().uuidString)"
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: .persistant,
                identityDomain: "private",
                type: DurableSnapshotProbeCell.self
            )

            let identity = await CellBase.defaultIdentityVault?.identity(
                for: "private", makeNewIfNotFound: true
            )
            let resolved = try await resolver.cellAtEndpoint(
                endpoint: "cell:///\(name)", requester: identity!
            )
            let cell = try XCTUnwrap(resolved as? DurableSnapshotProbeCell)
            cell.value = 42

            let persisted = await resolver.persistCellSnapshot(cell)
            XCTAssertTrue(persisted)

            let stored = try XCTUnwrap(
                resolver.tcUtility?.loadTypedEmitCell(with: cell.uuid)
                    as? DurableSnapshotProbeCell
            )
            XCTAssertEqual(stored.uuid, cell.uuid)
            XCTAssertEqual(stored.value, 42)
            XCTAssertFalse(stored as AnyObject === cell as AnyObject)
        }
    }

    func testPersistedDataTTLExpiryNotifiesAndRequiresExplicitActionByDefault() async throws {
        let resolver = CellResolver.sharedInstance
        let responder = LifecycleResponder()
        resolver.setCellLifecycleEventResponder(responder)

        try await withTempPersistenceContext { rootPath in
            let policy = CellLifecyclePolicy(
                memoryTTL: 0.10,
                warningLeadTime: 0,
                persistedDataTTL: 0.25,
                memoryExpiryAction: .persistAndUnload
            )

            let name = "TTL-Persist-Action-\(UUID().uuidString)"
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: .persistant,
                identityDomain: "private",
                lifecyclePolicy: policy,
                type: GeneralCell.self
            )

            let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
            let cell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)

            let persistedDirectory = URL(fileURLWithPath: rootPath)
                .appendingPathComponent("CellsContainer")
                .appendingPathComponent(cell.uuid)
            let requiresAction = await waitUntil(timeout: 3.0) {
                await responder.recorder.hasActionRequiredEvent(type: .persistedDataTTLExpired, uuid: cell.uuid)
            }
            XCTAssertTrue(requiresAction)
            XCTAssertTrue(FileManager.default.fileExists(atPath: persistedDirectory.path))

            try? await Task.sleep(nanoseconds: 250_000_000)
            await resolver.performLifecycleSweepNow()
            XCTAssertTrue(FileManager.default.fileExists(atPath: persistedDirectory.path))
        }
    }

    func testPersistedDataTTLDeletesOnlyWhenPolicyRequestsDeletion() async throws {
        let resolver = CellResolver.sharedInstance
        let responder = LifecycleResponder()
        resolver.setCellLifecycleEventResponder(responder)

        try await withTempPersistenceContext { rootPath in
            let policy = CellLifecyclePolicy(
                memoryTTL: 0.10,
                warningLeadTime: 0,
                persistedDataTTL: 0.25,
                persistedDataExpiryAction: .deletePersistedData,
                memoryExpiryAction: .persistAndUnload
            )

            let name = "TTL-Persist-Delete-\(UUID().uuidString)"
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: .persistant,
                identityDomain: "private",
                lifecyclePolicy: policy,
                type: GeneralCell.self
            )

            let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
            let cell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)

            let persistedDirectory = URL(fileURLWithPath: rootPath)
                .appendingPathComponent("CellsContainer")
                .appendingPathComponent(cell.uuid)
            let deleted = await waitUntil(timeout: 3.0) {
                !FileManager.default.fileExists(atPath: persistedDirectory.path)
            }
            XCTAssertTrue(deleted)
            XCTAssertFalse(FileManager.default.fileExists(atPath: persistedDirectory.path))
        }
    }

    func testPersistedDataTTLDeletesWhenResponderRequestsDeletion() async throws {
        let resolver = CellResolver.sharedInstance
        let responder = LifecycleResponder()
        await responder.recorder.setDeletePersistedDataOnExpiry(true)
        resolver.setCellLifecycleEventResponder(responder)

        try await withTempPersistenceContext { rootPath in
            let policy = CellLifecyclePolicy(
                memoryTTL: 0.10,
                warningLeadTime: 0,
                persistedDataTTL: 0.25,
                memoryExpiryAction: .persistAndUnload
            )

            let name = "TTL-Persist-Responder-Delete-\(UUID().uuidString)"
            try await resolver.addCellResolve(
                name: name,
                cellScope: .scaffoldUnique,
                persistency: .persistant,
                identityDomain: "private",
                lifecyclePolicy: policy,
                type: GeneralCell.self
            )

            let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true)
            let cell = try await resolver.cellAtEndpoint(endpoint: "cell:///\(name)", requester: identity!)

            let persistedDirectory = URL(fileURLWithPath: rootPath)
                .appendingPathComponent("CellsContainer")
                .appendingPathComponent(cell.uuid)
            let deleted = await waitUntil(timeout: 3.0) {
                !FileManager.default.fileExists(atPath: persistedDirectory.path)
            }
            XCTAssertTrue(deleted)
            XCTAssertFalse(FileManager.default.fileExists(atPath: persistedDirectory.path))
        }
    }

    func testLifecyclePolicyDecodesLegacyPayloadAsNotifyOnlyPersistedExpiry() throws {
        let data = Data("""
        {
          "memoryTTL": 1.0,
          "warningLeadTime": 0.0,
          "persistedDataTTL": 2.0,
          "memoryExpiryAction": "persistAndUnload"
        }
        """.utf8)

        let policy = try JSONDecoder().decode(CellLifecyclePolicy.self, from: data)

        XCTAssertEqual(policy.memoryTTL, 1.0)
        XCTAssertEqual(policy.persistedDataTTL, 2.0)
        XCTAssertEqual(policy.memoryExpiryAction, .persistAndUnload)
        XCTAssertEqual(policy.persistedDataExpiryAction, .notifyOnly)
    }

    func testLifecycleAlarmRoutesOnlyToOwnerAndAllowedIdentities() async throws {
        let resolver = CellResolver.sharedInstance
        resolver.setCellLifecycleEventResponder(nil)

        guard let vault = CellBase.defaultIdentityVault else {
            XCTFail("Missing identity vault")
            return
        }

        let ownerDomain = "ttl-owner-\(UUID().uuidString)"
        let allowedDomain = "ttl-allowed-\(UUID().uuidString)"
        let blockedDomain = "ttl-blocked-\(UUID().uuidString)"

        guard let owner = await vault.identity(for: ownerDomain, makeNewIfNotFound: true),
              let allowed = await vault.identity(for: allowedDomain, makeNewIfNotFound: true),
              let blocked = await vault.identity(for: blockedDomain, makeNewIfNotFound: true) else {
            XCTFail("Failed to create identities")
            return
        }

        let ownerEmitter = FlowElementPusherCell(owner: owner)
        let allowedEmitter = FlowElementPusherCell(owner: allowed)
        let blockedEmitter = FlowElementPusherCell(owner: blocked)

        try await resolver.setResolverEmitter(ownerEmitter, requester: owner)
        try await resolver.setResolverEmitter(allowedEmitter, requester: allowed)
        try await resolver.setResolverEmitter(blockedEmitter, requester: blocked)

        let ownerRecorder = LifecycleFlowRecorder()
        let allowedRecorder = LifecycleFlowRecorder()
        let blockedRecorder = LifecycleFlowRecorder()
        var cancellables = Set<AnyCancellable>()

        ownerEmitter.getFeedPublisher().sink(receiveCompletion: { _ in }, receiveValue: { flowElement in
            Task { await ownerRecorder.append(flowElement) }
        }).store(in: &cancellables)
        allowedEmitter.getFeedPublisher().sink(receiveCompletion: { _ in }, receiveValue: { flowElement in
            Task { await allowedRecorder.append(flowElement) }
        }).store(in: &cancellables)
        blockedEmitter.getFeedPublisher().sink(receiveCompletion: { _ in }, receiveValue: { flowElement in
            Task { await blockedRecorder.append(flowElement) }
        }).store(in: &cancellables)

        let policy = CellLifecyclePolicy(
            memoryTTL: 0.25,
            warningLeadTime: 0.20,
            persistedDataTTL: nil,
            memoryExpiryAction: .notifyOnly
        )

        let name = "TTL-Access-\(UUID().uuidString)"
        try await resolver.addCellResolve(
            name: name,
            cellScope: .scaffoldUnique,
            identityDomain: ownerDomain,
            lifecyclePolicy: policy,
            type: GeneralCell.self
        )

        let cell = await GeneralCell(owner: owner)
        try cell.agreementTemplate.addCondition(
            LifecycleAlertAccessCondition(
                allowedIdentityUUIDs: [allowed.uuid],
                includeSignatories: false
            )
        )
        try await resolver.registerNamedEmitCell(
            name: name,
            emitCell: cell,
            scope: .scaffoldUnique,
            identity: owner
        )

        let ownerReceived = await waitUntil(timeout: 2.0) {
            await ownerRecorder.hasEvent(type: .memoryTTLWarning, uuid: cell.uuid)
        }
        let allowedReceived = await waitUntil(timeout: 2.0) {
            await allowedRecorder.hasEvent(type: .memoryTTLWarning, uuid: cell.uuid)
        }
        let blockedReceived = await waitUntil(timeout: 0.8) {
            await blockedRecorder.hasEvent(type: .memoryTTLWarning, uuid: cell.uuid)
        }

        XCTAssertTrue(ownerReceived)
        XCTAssertTrue(allowedReceived)
        XCTAssertFalse(blockedReceived)
    }

    private func withTempPersistenceContext<T>(
        _ body: (String) async throws -> T
    ) async throws -> T {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("cellprotocol-lifecycle-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        setenv("HOME", tempRoot.path, 1)
        CellBase.documentRootPath = tempRoot.appendingPathComponent("CellsContainer").path
        let typedUtility = TypedCellUtility(storage: FileSystemCellStorage())
        CellBase.typedCellUtility = typedUtility
        CellResolver.sharedInstance.tcUtility = typedUtility
        return try await body(tempRoot.path)
    }

    private func waitUntil(
        timeout: TimeInterval,
        interval: TimeInterval = 0.05,
        condition: @escaping () async -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            await CellResolver.sharedInstance.performLifecycleSweepNow()
            if await condition() {
                return true
            }
            let sleepNanos = UInt64(interval * 1_000_000_000)
            try? await Task.sleep(nanoseconds: sleepNanos)
        }
        return false
    }
}
#endif
