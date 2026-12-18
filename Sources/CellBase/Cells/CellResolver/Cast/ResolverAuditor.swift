// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  File.swift
//  
//
//  Created by Kjetil Hustveit on 26/11/2022.
//

import Foundation

actor ResolverAuditor {
    enum AuditorError: Error {
        case registerAtAlreadyTakenEndpoint
        case duplicatedEndpointName
        case personalInstanceAlreadyRegistered
        case persistedInstanceAlreadyRegistered
    }
    struct CellInstanceWrapper {
//        let endpoints: [String] // Deprecate it
        let emit: Emit
        var refCount: Int = 1
        mutating func increment() -> Int {
            refCount += 1
            return refCount
        }
        mutating func decrement() -> Int {
            refCount -= 1
            return refCount
        }
    }
    
    private var namedCellResolves = [String : CellResolve]()
    private var loadCellFacilitators = [String : CellClusterFacilitator]()
    
//    private var cellInstances = [CellInstanceWrapper]()
    
    private var personalCellReferences = [String: [CellInstanceWrapper]]() // keys are Identity.uuid
    
    private var cellInstanceDict = [String : CellInstanceWrapper]()
    private var namedCellsDict = [String: String]() // ["name" : "uuid"]
    private var reversedNamedCellsDict = [String: String]() // ["uuid" : "name"]
    
    private var personalCellReferenceDict = [String : [String : String]]()

    // MARK: Durable owner-bound register
    //
    // The resolver owns the identity/entity-unique mappings of persistent
    // Cells, in RAM and on disk. A host restore (`restoreIdentityNamedCellsFillingGaps`)
    // still works, but a host that forgets it no longer makes the resolver
    // create a new, empty Cell beside the stored one.

    static let durableRegisterFileName = "OwnerBoundCellRegister.json"

    enum DurableRegisterError: Error {
        case unreadable
        case writeFailed(Error)
    }

    /// Document root the durable register was last loaded from; a different
    /// root (or a simulated restart) loads again.
    private var durableRegisterRoot: String??
    private var durablePersonalReferences = [String: [String: String]]()
    private var durableRegisterUnreadable = false

    private static func durableRegisterURL() -> URL? {
        guard let root = CellBase.documentRootPath, root.isEmpty == false else { return nil }
        return URL(fileURLWithPath: root).appendingPathComponent(durableRegisterFileName)
    }

    /// Loads the durable register once per document root and fills gaps in the
    /// live table. A live mapping is never replaced by a stored one.
    private func ensureDurableRegisterLoaded() {
        let root = CellBase.documentRootPath
        if case .some(let loadedRoot) = durableRegisterRoot, loadedRoot == root { return }
        durableRegisterRoot = .some(root)
        durablePersonalReferences = [:]
        durableRegisterUnreadable = false
        guard let url = Self.durableRegisterURL(),
              FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        do {
            let data = try Data(contentsOf: url)
            durablePersonalReferences = try JSONDecoder().decode([String: [String: String]].self, from: data)
        } catch {
            // Fail closed: never overwrite a register we could not read, and
            // never create new persistent owner-bound Cells beside it.
            durableRegisterUnreadable = true
            CellBase.diagnosticLog(
                "Owner-bound cell register unreadable at \(url.path): \(error); refusing to create or rewrite",
                domain: .resolver
            )
            return
        }
        for (identityUUID, references) in durablePersonalReferences {
            for (name, cellUUID) in references where personalCellReferenceDict[identityUUID]?[name] == nil {
                personalCellReferenceDict[identityUUID, default: [:]][name] = cellUUID
            }
        }
    }

    private func saveDurableRegister() throws {
        guard let url = Self.durableRegisterURL() else { return }
        guard durableRegisterUnreadable == false else { throw DurableRegisterError.unreadable }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(durablePersonalReferences).write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            throw DurableRegisterError.writeFailed(error)
        }
    }

    /// True when new persistent owner-bound Cells may be created: the register
    /// was readable (or there is no document root to keep one in).
    func durableRegisterIsWritable() -> Bool {
        ensureDurableRegisterLoaded()
        return durableRegisterUnreadable == false
    }

    /// Records the mapping of a persistent owner-bound Cell on disk. On failure
    /// the caller must undo the live registration.
    func recordDurablePersonalReference(cellUUID: String, name: String, identityUUID: String) throws {
        ensureDurableRegisterLoaded()
        let previous = durablePersonalReferences[identityUUID]?[name]
        guard previous != cellUUID else { return }
        durablePersonalReferences[identityUUID, default: [:]][name] = cellUUID
        do {
            try saveDurableRegister()
        } catch {
            durablePersonalReferences[identityUUID]?[name] = previous
            if durablePersonalReferences[identityUUID]?.isEmpty == true {
                durablePersonalReferences[identityUUID] = nil
            }
            throw error
        }
    }

    /// Adds host-supplied mappings of persistent names to the durable register.
    /// A host table never removes a stored mapping: only the resolver's own
    /// unregister does, so a stale or partial host table cannot orphan a Cell.
    private func syncDurableRegister(fromLiveFor identityUUIDs: some Sequence<String>) {
        guard Self.durableRegisterURL() != nil, durableRegisterUnreadable == false else { return }
        var changed = false
        for identityUUID in identityUUIDs {
            for (name, cellUUID) in personalCellReferenceDict[identityUUID] ?? [:]
            where namedCellResolves[name]?.cellPersistancy == .persistant
                && durablePersonalReferences[identityUUID]?[name] != cellUUID {
                durablePersonalReferences[identityUUID, default: [:]][name] = cellUUID
                changed = true
            }
        }
        guard changed else { return }
        do {
            try saveDurableRegister()
        } catch {
            CellBase.diagnosticLog("Owner-bound cell register not written: \(error)", domain: .resolver)
        }
    }

    func registerReference(_ cell: Emit, endpoint: String? = nil) throws {
        let refCount = cellInstanceDict[cell.uuid]?.increment()
        if refCount == nil {
            cellInstanceDict[cell.uuid] = CellInstanceWrapper( emit: cell)
            if let endpoint = endpoint {
                try register(name: endpoint, for: cell.uuid)
            }
        }
    }

    /// Atomically installs a previously validated persisted shared Cell under
    /// its manifest endpoint. Unlike the legacy `registerReference`, this also
    /// repairs the name mapping when the UUID is already known, and it never
    /// replaces a live endpoint or an in-memory instance with an ambiguous
    /// decoded object.
    func registerPersistedNamedReference(_ cell: Emit, endpoint: String) throws {
        if let existingUUID = namedCellsDict[endpoint], existingUUID != cell.uuid {
            throw AuditorError.registerAtAlreadyTakenEndpoint
        }
        if let existingEndpoint = reversedNamedCellsDict[cell.uuid],
           existingEndpoint != endpoint {
            throw AuditorError.registerAtAlreadyTakenEndpoint
        }
        if let existing = cellInstanceDict[cell.uuid] {
            guard existing.emit === cell else {
                throw AuditorError.persistedInstanceAlreadyRegistered
            }
        } else {
            cellInstanceDict[cell.uuid] = CellInstanceWrapper(emit: cell)
        }
        namedCellsDict[endpoint] = cell.uuid
        reversedNamedCellsDict[cell.uuid] = endpoint
    }

    func canRegisterPersistedNamedReference(uuid: String, endpoint: String) -> Bool {
        if let existingUUID = namedCellsDict[endpoint], existingUUID != uuid {
            return false
        }
        if let existingEndpoint = reversedNamedCellsDict[uuid],
           existingEndpoint != endpoint {
            return false
        }
        // A decoded restore candidate must never replace or alias a live
        // in-memory object, even when it claims the same UUID.
        return cellInstanceDict[uuid] == nil
    }
    
    func register(name: String, for uuid: String) throws {
        if let existing = namedCellsDict[name] {
            if existing == uuid {
                reversedNamedCellsDict[uuid] = name
                return
            }
            if cellInstanceDict[existing] == nil {
                namedCellsDict[name] = uuid
                reversedNamedCellsDict[existing] = nil
                reversedNamedCellsDict[uuid] = name
                return
            }
            throw AuditorError.registerAtAlreadyTakenEndpoint
        }
        namedCellsDict[name] = uuid
        reversedNamedCellsDict[uuid] = name
    }
    
    func unregisterReference(uuid: String? = nil, endpoint: String? = nil) {
        if let uuid = uuid {
            let refCount = cellInstanceDict[uuid]?.decrement()
            if refCount == 0 {
                cellInstanceDict[uuid] = nil
                if let name = reversedNamedCellsDict[uuid] {
                    namedCellsDict[name] = nil
                }
            }
        }
        if let endpoint = endpoint {
            unregister(name: endpoint)
        }
    }

    func evictCellInstance(uuid: String) {
        cellInstanceDict[uuid] = nil
    }
    
    func unregister(name: String) {
        if let uuid = namedCellsDict[name] {
            namedCellsDict[name] = nil
            reversedNamedCellsDict[uuid] = nil
        }
    }
    
    
//    func registerReference1(_ cell: Emit, endpoint: String? = nil) throws {
//        if let index = indexOfInstance(uuid: cell.uuid, endpoint: endpoint) {
//            var instance = cellInstances[index]
//            if instance.emit.uuid != cell.uuid {
//                throw AuditorError.registerAtAlreadyTakenEndpoint
//            }
//            instance.refCount += 1
//            cellInstances[index] = instance
//            return
//        }
//        let instance = CellInstanceWrapper(
//            endpoints: endpoint.map{[$0]} ?? [],
//            emit: cell)
//        cellInstances.append(instance)
//    }
    
    
    // This should be refactored to lookup in the identity's entity - have in mind when going through permissions
    
    // identity.name.uuid
    
    func registerPersonalReference(_ cell: Emit, endpoint: String, identity: Identity) throws {
        ensureDurableRegisterLoaded()
        CellBase.diagnosticLog(
            "registerPersonalReference endpoint=\(endpoint) identity=\(identity.uuid) cell=\(cell.uuid)",
            domain: .resolver
        )
        if let registeredUUID = personalCellReferenceDict[identity.uuid]?[endpoint] {
            guard registeredUUID == cell.uuid else {
                throw AuditorError.registerAtAlreadyTakenEndpoint
            }
            if let registered = cellInstanceDict[cell.uuid] {
                guard registered.emit === cell else {
                    throw AuditorError.personalInstanceAlreadyRegistered
                }
                _ = cellInstanceDict[cell.uuid]?.increment()
            } else {
                // The identity/endpoint mapping is the already elected winner.
                // Reattach its decoded instance only after the live object has
                // been evicted; never replace a live object claiming that UUID.
                cellInstanceDict[cell.uuid] = CellInstanceWrapper(emit: cell)
            }
            return
        }

        if personalCellReferenceDict[identity.uuid] == nil {
            guard cellInstanceDict[cell.uuid] == nil else {
                throw AuditorError.personalInstanceAlreadyRegistered
            }
            cellInstanceDict[cell.uuid] = CellInstanceWrapper(emit: cell)
            personalCellReferenceDict[identity.uuid] = [endpoint: cell.uuid]
            return
        }

        if let registered = cellInstanceDict[cell.uuid] {
            guard registered.emit === cell else {
                throw AuditorError.personalInstanceAlreadyRegistered
            }
            _ = cellInstanceDict[cell.uuid]?.increment()
        } else {
            cellInstanceDict[cell.uuid] = CellInstanceWrapper(emit: cell)
        }

        personalCellReferenceDict[identity.uuid]?[endpoint] = cell.uuid
    }
    

    func celluuid(for name: String) -> String? {
        
        return self.namedCellsDict[ name]
    }
    
    func cellname(for uuid: String) -> String? {
        return self.reversedNamedCellsDict[uuid]
    }
    
    
    func loadCellInstance(forEndpoint endpoint: String) -> Emit? {
        if let uuid = namedCellsDict[endpoint] {
            _ = cellInstanceDict[uuid]?.increment()
            return cellInstanceDict[uuid]?.emit
        }
        return nil
    }
    
    /// Name an owner-bound (identity- or entity-unique) instance is registered under.
    func personalCellName(for uuid: String) -> String? {
        ensureDurableRegisterLoaded()
        for names in personalCellReferenceDict.values {
            if let name = names.first(where: { $0.value == uuid })?.key { return name }
        }
        return nil
    }

    /// Identities that hold an owner-bound instance under `name`, live or stored.
    func identityUUIDs(withPersonalReferenceNamed name: String) -> [String] {
        ensureDurableRegisterLoaded()
        return personalCellReferenceDict.compactMap { identityUUID, names in
            names[name] == nil ? nil : identityUUID
        }.sorted()
    }

    func loadIdentityCellInstance(uuid: String? = nil, name: String, identity: Identity) -> Emit? {
        ensureDurableRegisterLoaded()
        guard let uuid = personalCellReferenceDict[identity.uuid]?[name] else {
            return nil
        }
        
        return cellInstanceDict[uuid]?.emit
    }
    
    func loadIdentityCellUuid(uuid: String? = nil, name: String, identity: Identity) -> String? {
        ensureDurableRegisterLoaded()
        guard let uuid = personalCellReferenceDict[identity.uuid]?[name] else {
            return nil
        }
        
        return uuid
    }
    
    func unregisterIdentityReference(uuid: String? = nil, name: String, identity: Identity) {
        ensureDurableRegisterLoaded()
        guard let registeredUUID = personalCellReferenceDict[identity.uuid]?[name],
              uuid == nil || uuid == registeredUUID else {
            return
        }

        // Remove the identity-to-cell mapping even when the decoded Cell has
        // not entered the in-memory instance table yet. This is required when
        // rejecting corrupt or cross-identity persisted metadata.
        personalCellReferenceDict[identity.uuid]?[name] = nil
        if personalCellReferenceDict[identity.uuid]?.isEmpty == true {
            personalCellReferenceDict[identity.uuid] = nil
        }
        if durablePersonalReferences[identity.uuid]?[name] == registeredUUID {
            durablePersonalReferences[identity.uuid]?[name] = nil
            if durablePersonalReferences[identity.uuid]?.isEmpty == true {
                durablePersonalReferences[identity.uuid] = nil
            }
            do {
                try saveDurableRegister()
            } catch {
                CellBase.diagnosticLog("Owner-bound cell register not written after unregister: \(error)", domain: .resolver)
            }
        }

        let refCount = cellInstanceDict[registeredUUID]?.decrement()
        if refCount == 0 {
            cellInstanceDict[registeredUUID] = nil
        }

//        guard var instances = personalCellReferences[identity.uuid],
//              let index = indexOfInstance(uuid: uuid, endpoint: endpoint, instances: instances) else {return}
//        var instance = cellInstances[index]
//        instance.refCount -= 1
//        if instance.refCount > 0 {
//            instances[index] = instance
//        } else {
//            instances.remove(at: index)
//        }
    }

    func loadCellInstance(forUUID uuid: String) -> Emit? {
        return cellInstanceDict[uuid]?.emit
    }
    
    func storeNamedResolve(resolve: CellResolve) throws {
        if namedCellResolves[resolve.name] != nil {
            throw AuditorError.duplicatedEndpointName
        }
        CellBase.diagnosticLog("Adding resolve: \(resolve.name)", domain: .resolver)
        namedCellResolves[resolve.name] = resolve
    }

    func unregisterSharedReference(endpoint: String) {
        guard let uuid = namedCellsDict[endpoint] else {
            return
        }
        namedCellsDict[endpoint] = nil
        reversedNamedCellsDict[uuid] = nil
        cellInstanceDict[uuid] = nil
    }
    
    func loadNamedResolve(_ name: String) -> CellResolve? {
        namedCellResolves[name]
    }
    
    func storeFacilitator(facilitator: CellClusterFacilitator?, for uuid: String) {
        loadCellFacilitators[uuid] = facilitator
    }
    
    func loadFacilitator(_ uuid: String) -> CellClusterFacilitator?{
        loadCellFacilitators[uuid]
    }
    
    func auditorState() -> String {
        let state = "namedCellResolves: \(namedCellResolves) loadCellFacilitators: \(loadCellFacilitators) cellInstances: \(cellInstanceDict)"
        return state
    }
    
    
    func namedCells() -> [String: String] {
        return namedCellsDict
    }
    
    func setNamedCells(_ namedCells: [String: String]) {
        // generate reversed
        
        self.namedCellsDict = namedCells
        self.reversedNamedCellsDict = [String : String]()
        for (name, uuid) in namedCells {
            self.reversedNamedCellsDict[uuid] = name
        }
        CellBase.diagnosticLog("set named cells: \(namedCellsDict)", domain: .resolver)
        CellBase.diagnosticLog("set reversed name cells: \(reversedNamedCellsDict)", domain: .resolver)
    }
    
    func identityNamedCells() -> [String: [String: String]] {
        ensureDurableRegisterLoaded()
        return personalCellReferenceDict
    }
    
    func setIdentityNamedCells(_ identityNamedCells: [String: [String: String]]) {
        ensureDurableRegisterLoaded()
        self.personalCellReferenceDict = identityNamedCells
        syncDurableRegister(fromLiveFor: identityNamedCells.keys)
    }

    func replaceIdentityNamedCells(_ namedCells: [String: String], for identityUUID: String) {
        ensureDurableRegisterLoaded()
        personalCellReferenceDict[identityUUID] = namedCells
        syncDurableRegister(fromLiveFor: [identityUUID])
    }

    func restoreIdentityNamedCellsFillingGaps(
        _ restored: [String: [String: String]]
    ) -> [String: [String: String]] {
        ensureDurableRegisterLoaded()
        var merged = restored
        for (identityUUID, liveReferences) in personalCellReferenceDict {
            var references = merged[identityUUID] ?? [:]
            for (endpoint, cellUUID) in liveReferences {
                references[endpoint] = cellUUID
            }
            if references.isEmpty == false {
                merged[identityUUID] = references
            }
        }
        personalCellReferenceDict = merged
        syncDurableRegister(fromLiveFor: restored.keys)
        return merged
    }

    func resolveSnapshots() -> [CellResolverResolveSnapshot] {
        namedCellResolves.values.map { resolve in
            CellResolverResolveSnapshot(
                name: resolve.name,
                cellType: String(describing: resolve.cellType),
                cellScope: resolve.cellScope,
                persistancy: resolve.cellPersistancy,
                identityDomain: resolve.identityDomain,
                hasLifecyclePolicy: resolve.lifecyclePolicy != nil
            )
        }
    }

    func namedResolves() -> [CellResolve] {
        Array(namedCellResolves.values)
    }

#if DEBUG
    func resetRuntimeStateForTesting() {
        namedCellResolves.removeAll(keepingCapacity: false)
        loadCellFacilitators.removeAll(keepingCapacity: false)
        personalCellReferences.removeAll(keepingCapacity: false)
        cellInstanceDict.removeAll(keepingCapacity: false)
        namedCellsDict.removeAll(keepingCapacity: false)
        reversedNamedCellsDict.removeAll(keepingCapacity: false)
        personalCellReferenceDict.removeAll(keepingCapacity: false)
        // A simulated restart reads the durable register from disk again.
        durableRegisterRoot = nil
        durablePersonalReferences.removeAll(keepingCapacity: false)
        durableRegisterUnreadable = false
    }
#endif

    func sharedNamedInstanceSnapshots() -> [CellResolverNamedInstanceSnapshot] {
        namedCellsDict.compactMap { name, uuid in
            guard cellInstanceDict[uuid] != nil else { return nil }
            return CellResolverNamedInstanceSnapshot(name: name, uuid: uuid)
        }
    }

    func identityNamedInstanceSnapshots() -> [CellResolverNamedInstanceSnapshot] {
        personalCellReferenceDict.flatMap { identityUUID, names in
            names.compactMap { name, uuid in
                guard cellInstanceDict[uuid] != nil else { return nil }
                return CellResolverNamedInstanceSnapshot(name: name, uuid: uuid, identityUUID: identityUUID)
            }
        }
    }
    
}
