// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  AppInitializer.swift
//  HAVEN_MVP
//
//  Created by Assistant on 19/12/2025.
//

import Foundation
@_spi(HAVENRuntime) import CellBase

public enum AppInitializer {
    private static let localRuntimeOnlyVerifierFlagPath = "/tmp/binding-verifier-local-runtime.flag"
    private static var didPrepareLocalRuntime = false
    private static var didInitialize = false
    private static var scaffoldCellsDict = [String : String]()
    @MainActor private static var initializationTask: Task<Void, Never>?
    @MainActor private static var localPreparationTask: Task<Void, Never>?
    @MainActor private static var deferredPortholeSetupTask: Task<Void, Never>?

#if DEBUG
    @_spi(Testing) @MainActor
    public static func resetRuntimeStateForTesting(scaffoldCells: [String: String] = [:]) async {
        let tasks = [initializationTask, localPreparationTask, deferredPortholeSetupTask].compactMap { $0 }
        tasks.forEach { $0.cancel() }
        initializationTask = nil
        localPreparationTask = nil
        deferredPortholeSetupTask = nil
        for task in tasks {
            await task.value
        }
        didPrepareLocalRuntime = false
        didInitialize = false
        scaffoldCellsDict = scaffoldCells
    }
#endif
    /// Perform early, one-time app initialization for CellBase defaults.
    /// Call this from your App's init or the first scene's task.
    @MainActor
    public static func prepareLocalRuntime() async {
        await ensureLocalRuntimeIdentityVault()
        if didPrepareLocalRuntime { return }
        if let localPreparationTask {
            await localPreparationTask.value
            return
        }

        let task = Task { @MainActor in
            guard !didPrepareLocalRuntime else {
                localPreparationTask = nil
                return
            }
            CellBase.diagnosticLog("Preparing App local runtime", domain: .lifecycle)
            do {
                let resolver = CellResolver.sharedInstance
                CellBase.sendDataAsText = true
                CellBase.defaultCellResolver = resolver

#if DEBUG
                CellBase.webSocketSecurityPolicy = .developmentOnlyInsecureAllowed
#else
                CellBase.webSocketSecurityPolicy = .requireTLS
#endif

                CellBase.documentRootPath = runtimeDocumentRootPath()

                if resolver.tcUtility == nil {
                    let tcUtility = TypedCellUtility(storage: FileSystemCellStorage())
                    resolver.tcUtility = tcUtility
                    CellBase.typedCellUtility = tcUtility
                } else if CellBase.typedCellUtility == nil {
                    CellBase.typedCellUtility = resolver.tcUtility
                }

                try await resolver.registerDefaultWebSocketBridgeTransports()

                if CellBase.hostname != "localhost", CellBase.hostname != "" {
                    resolver.registerRemoteCellHost(
                        CellBase.hostname,
                        route: RemoteCellHostRoute(websocketEndpoint: "bridgehead", schemePreference: .automatic)
                    )
                }

                try loadScaffoldCellsDict()
                try await registerDefaultCellResolves(on: resolver)
                scheduleDeferredPortholeSetupIfNeeded()

                didPrepareLocalRuntime = true
                CellBase.diagnosticLog("Finished preparing local CellBase toolchain", domain: .lifecycle)
            } catch {
                CellBase.diagnosticLog("Error when preparing local toolchain. Error: \(error)", domain: .lifecycle)
            }
            localPreparationTask = nil
            CellBase.diagnosticLog("Finished App local runtime preparation", domain: .lifecycle)
        }
        localPreparationTask = task
        await task.value
    }

    private static func ensureLocalRuntimeIdentityVault() async {
        if CellBase.defaultIdentityVault == nil {
            CellBase.defaultIdentityVault = await EphemeralIdentityVault().initialize()
        }
    }

    @MainActor
    public static func initialize() async {
        if shouldUseLocalRuntimeOnlyForVerifier() {
            await prepareLocalRuntime()
            return
        }

        if didInitialize { return }
        if let initializationTask {
            await initializationTask.value
            return
        }

        let task = Task { @MainActor in
            guard !didInitialize else {
                initializationTask = nil
                return
            }
            CellBase.diagnosticLog("Initializing App", domain: .lifecycle)
            // 1) Identity vault
            let identityVault = IdentityVault.shared
            _ = await identityVault.initialize()
            // A dismissed Face ID sheet also returns here. An unauthenticated
            // vault must not become the default: its "private" identity would
            // have no key material and every identity-unique cell would fail
            // owner validation downstream. Leave whatever vault is active and
            // let the next surface ask again.
            guard await identityVault.isAuthenticated else {
                CellBase.diagnosticLog("Owner authentication not completed; app initialization deferred.", domain: .identity)
                initializationTask = nil
                return
            }
            CellBase.defaultIdentityVault = identityVault
            await prepareLocalRuntime()

            // 8) Optionally load default CellConfigurations from a folder (adjust to your environment)
            // if let defaultUrl = URL(string: "file:///Users/Shared/CellsContainer/CellConfigurations/") {
            //     try? loadCellConfigurations(from: defaultUrl)
            // }

            didInitialize = true
            CellBase.diagnosticLog("Finished configuring CellBase toolchain", domain: .lifecycle)
            initializationTask = nil
            CellBase.diagnosticLog("Finished App initialization", domain: .lifecycle)
        }
        initializationTask = task
        await task.value
    }

    private static func shouldUseLocalRuntimeOnlyForVerifier(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if FileManager.default.fileExists(atPath: localRuntimeOnlyVerifierFlagPath) {
            return true
        }

        let isRunningTests = environment["XCTestConfigurationFilePath"] != nil
            || Bundle.main.bundlePath.hasSuffix(".xctest")
            || ProcessInfo.processInfo.arguments.contains { argument in
                argument.hasSuffix(".xctest") || argument.contains(".xctest/")
            }
        guard isRunningTests else {
            return false
        }

        let configuredMode = environment["BINDING_VERIFIER_IDENTITY_MODE"]
            ?? environment["HAVEN_APP_INITIALIZER_IDENTITY_MODE"]

        guard let mode = configuredMode?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
              !mode.isEmpty else {
            return true
        }

        switch mode {
        case "apple", "keychain", "production":
            return false
        case "startup", "local", "test", "deterministic", "ephemeral":
            return true
        default:
            return false
        }
    }

    private static var isXCTestOrSwiftPMTestHost: Bool {
        CellApple.isXCTestOrSwiftPMTestHost
    }

    @MainActor
    private static func registerDefaultCellResolves(on resolver: CellResolver) async throws {
        try await registerResolve(
            on: resolver,
            name: "GeneralCell",
            cellScope: .template,
            identityDomain: "private",
            type: GeneralCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "GeneralCellTemplate",
            cellScope: .template,
            identityDomain: "private",
            type: GeneralCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "CloudBridge",
            cellScope: .template,
            identityDomain: "private",
            type: BridgeBase.self
        )
        try await registerResolve(
            on: resolver,
            name: "EntityAnchor",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: EntityAnchorCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "ShoppingHandler",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: ShoppingHandlerCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "Porthole",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: OrchestratorCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "Perspective",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: PerspectiveCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "PlaceContext",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: PlaceContextCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "SocialPresenceContext",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: SocialPresenceContextCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "TimeRhythmContext",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: TimeRhythmContextCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "ContextFlowFilter",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: ContextFlowFilterCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "Vault",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: VaultCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "GraphIndex",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: GraphIndexCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "FileCrypto",
            cellScope: .template,
            identityDomain: "private",
            type: FileCryptoCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "CommonsResolver",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: CommonsResolverCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "CommonsTaxonomy",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: CommonsTaxonomyCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "EntityAtlas",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: EntityAtlasInspectorCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "FlowProbe",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: FlowProbeCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "FlowCache",
            cellScope: .identityUnique,
            persistency: .ephemeral,
            identityDomain: "private",
            type: FlowCacheCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "StateSnapshot",
            cellScope: .identityUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: StateSnapshotCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "TrustedIssuers",
            cellScope: .scaffoldUnique,
            persistency: .persistant,
            identityDomain: "private",
            type: TrustedIssuerCell.self
        )
        try await registerResolve(
            on: resolver,
            name: "Chat",
            cellScope: .scaffoldUnique,
            identityDomain: "private",
            type: ChatCell.self
        )
        try await registerEntityScannerResolve(on: resolver)

        if #available(macOS 26.0, iOS 27.0, tvOS 27.0, watchOS 20.0, *) {
            try await registerResolve(
                on: resolver,
                name: "AppleIntelligence",
                cellScope: .identityUnique,
                persistency: .persistant,
                identityDomain: "private",
                type: AppleIntelligenceCell.self
            )
        } else {
            CellBase.diagnosticLog("OS not supported for AppleIntelligenceCell", domain: .lifecycle)
        }
    }

    /// Register the CellApple-owned scanner without initializing a vault,
    /// Porthole, authentication UI, or other host lifecycle state. Hosts that
    /// deliberately own their bootstrap sequence can use this narrow API while
    /// keeping the concrete scanner implementation inside CellApple.
    @MainActor
    public static func registerEntityScannerResolve(on resolver: CellResolver) async throws {
        // Identity-unique: the scanner's encounters and radar are the owner's,
        // and a scaffold-unique instance denied every identity but the one
        // that happened to create it. Only one identity drives local
        // surfaces at a time, so the radio is not shared in practice.
        try await registerResolve(
            on: resolver,
            name: "EntityScanner",
            cellScope: .identityUnique,
            identityDomain: "private",
            type: EntityScannerCell.self
        )
    }

    @MainActor
    private static func registerResolve<CellType: Emit & OwnerInstantiable>(
        on resolver: CellResolver,
        name: String,
        cellScope: CellUsageScope,
        persistency: Persistancy? = nil,
        identityDomain: String,
        type: CellType.Type
    ) async throws {
        do {
            if let persistency {
                try await resolver.addCellResolve(
                    name: name,
                    cellScope: cellScope,
                    persistency: persistency,
                    identityDomain: identityDomain,
                    type: type
                )
            } else {
                try await resolver.addCellResolve(
                    name: name,
                    cellScope: cellScope,
                    identityDomain: identityDomain,
                    type: type
                )
            }
        } catch {
            let description = String(describing: error).lowercased()
            guard description.contains("duplicatedendpointname")
                    || description.contains("registeratalreadytakenendpoint") else {
                throw error
            }
        }
    }

    @MainActor
    private static func scheduleDeferredPortholeSetupIfNeeded() {
        guard deferredPortholeSetupTask == nil else { return }
        deferredPortholeSetupTask = Task { @MainActor in
            do {
                try await setupPorthole()
            } catch {
                CellBase.diagnosticLog("Deferred Porthole setup failed with error: \(error)", domain: .lifecycle)
            }
        }
    }

    private static func documentsDirectoryPath() -> String {
        let urls = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)
        return urls.first?.path ?? ""
    }

    private static func runtimeDocumentRootPath() -> String {
        if isXCTestOrSwiftPMTestHost {
            return CellApple.getDocumentsDirectory().path
        }
        return documentsDirectoryPath()
    }
    
    static func loadScaffoldCellsDict() throws {
        let scaffoldCellsDictURL = getDocumentsDirectory().appending(path: "ScaffoldCells.json")
        let fileManager = FileManager()
        if fileManager.fileExists(atPath: scaffoldCellsDictURL.path()) {
            let scaffoldCellsDictJson = try Data(contentsOf: scaffoldCellsDictURL)
            AppInitializer.scaffoldCellsDict = try JSONDecoder().decode([String : String].self, from: scaffoldCellsDictJson)
        }
    }
    
    static func saveScaffoldCellsDict() throws {
        let scaffoldCellsDictJson = try JSONEncoder().encode(self.scaffoldCellsDict)
        try scaffoldCellsDictJson.write(to: getDocumentsDirectory().appending(path: "ScaffoldCells.json"))
    }
    
    static func getDocumentsDirectory() -> URL {
        CellApple.getDocumentsDirectory()
    }
    static func setupPorthole() async throws {
        CellBase.diagnosticLog("Setup Porthole", domain: .lifecycle)
            if let identity = await CellBase.defaultIdentityVault?.identity(for: "private", makeNewIfNotFound: true) {
                // Check whether Porthole exists in filesystem
                let resolver = CellResolver.sharedInstance
                
                if let porthole = try await self.getPorthole(identity: identity) {
                    
                    let resolverEmitter = FlowElementPusherCell(owner: identity)
                    try await resolver.setResolverEmitter(resolverEmitter, requester: identity)
                    let status = try await porthole.attach(emitter: resolverEmitter, label: "resolver", requester: identity)
                    
                    if status == .connected {
                        try await porthole.absorbFlow(label: "resolver", requester: identity)
                        
                        let resolverEmitterTestFlowElement = FlowElement(title: "Test Resolver", content: .string("Nothing to see here..."), properties: FlowElement.Properties(type: .content, contentType: .string))
                        
                        resolverEmitter.pushFlowElement(resolverEmitterTestFlowElement, requester: identity)
                    }
//                    self.cockpitCell = porthole
//                    self.selectedAgreement = cockpitCell?.agreementTemplate
                }
                // The resolver never creates identities. "Identities" is a shared
                // Cell in the default "scaffold" domain, so provision that here.
                _ = await CellBase.defaultIdentityVault?.identity(for: "scaffold", makeNewIfNotFound: true)
                // Make a Identities Cell for handling interactions with identities (never expose identity vaults)
                try await resolver.addCellResolve(name: "Identities", cellScope: .scaffoldUnique, type: IdentitiesCell.self)
            }
        
    }
    
    @_spi(Testing) public static func getPorthole(identity: Identity) async throws -> OrchestratorCell? {
        let resolver = CellResolver.sharedInstance
        let identityScopedKey = portholeScaffoldKey(for: identity)
        var seenPersistedUUIDs = Set<String>()
        let persistedCandidates = [
            self.scaffoldCellsDict[identityScopedKey],
            self.scaffoldCellsDict["Porthole"]
        ].compactMap { $0 }.filter { seenPersistedUUIDs.insert($0).inserted }

        for portholeUUID in persistedCandidates {
            let fileManager = FileManager()
            let portholeURL = getDocumentsDirectory().appending(path: "CellsContainer/\(portholeUUID)")

            if fileManager.fileExists(atPath: portholeURL.path()) {
                // Decode without installing runtime state. Orchestrator
                // readiness restores persisted resolver maps, so owner proof
                // must be established first.
                let loadResult = resolver.tcUtility?.loadTypedEmitCellResult(
                    at: "CellsContainer/\(portholeUUID)"
                ) ?? .unavailable
                switch loadResult {
                case .missing:
                    continue
                case .unavailable:
                    throw CellSetupError.persistedCellUnavailable
                case .loaded(let loadedCell):
                    guard let porthole = loadedCell as? OrchestratorCell else {
                        throw CellSetupError.persistedCellUnavailable
                    }
                    guard await porthole.bindStoredOwnerToRuntimeIdentity(identity) else {
                        CellBase.diagnosticLog(
                            "Ignoring persisted Porthole without owner key proof cell=\(portholeUUID)",
                            domain: .lifecycle
                        )
                        continue
                    }
                    do {
                        try await porthole.ensureRuntimeReady()
                        try await resolver.registerNamedEmitCell(name: "Porthole", emitCell: porthole, scope: .identityUnique, identity: identity)
                        self.scaffoldCellsDict[identityScopedKey] = porthole.uuid
                        try self.saveScaffoldCellsDict()
                        CellBase.diagnosticLog("Porthole loaded as persisted on disk", domain: .lifecycle)
                        return porthole
                    } catch {
                        CellBase.diagnosticLog("Getting porthole from disk failed with error: \(error)", domain: .lifecycle)
                        throw error
                    }
                }
            }
        }
        if let porthole = try await resolver.cellAtEndpoint(endpoint: "cell:///Porthole", requester: identity) as? OrchestratorCell {
            // The resolver already persisted this identity-unique Cell using
            // its owner-bound encryption policy. Do not overwrite it through
            // the legacy plaintext-compatible storage overload here.
            try await resolver.registerNamedEmitCell(name: "Porthole", emitCell: porthole, scope: .identityUnique, identity: identity)
            self.scaffoldCellsDict[identityScopedKey] = porthole.uuid
            try self.saveScaffoldCellsDict()
            CellBase.diagnosticLog("Porthole loaded as new and pristine", domain: .lifecycle)
            return porthole
            
        }
        return nil // or throw?
    }

    private static func portholeScaffoldKey(for identity: Identity) -> String {
        let fingerprint = identity.signingPublicKeyFingerprint ?? "missing-signing-key"
        return "Porthole|\(identity.uuid)|\(fingerprint)"
    }
}
