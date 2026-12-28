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
        /// The name belongs to a stored shared Cell. Nothing may take it over.
        case nameHeldByStoredCell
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

    // MARK: Durable shared register
    //
    // Which stored Cell a shared (scaffold-unique) name points at. A name with a
    // stored Cell is never given to another Cell: a missing or unreadable Cell is
    // an error to report, not a reason to start over with an empty one.

    static let sharedRegisterFileName = "SharedCellRegister.json"

    private var sharedRegisterRoot: String??
    private var durableSharedReferences = [String: String]()
    private var sharedRegisterUnreadable = false
    private var sharedRegisterExists = false
    /// When true, a missing register file is an error, never "nothing stored yet".
    private var sharedRegisterMustExist = false

    private static func sharedRegisterURL() -> URL? {
        guard let root = CellBase.documentRootPath, root.isEmpty == false else { return nil }
        return URL(fileURLWithPath: root).appendingPathComponent(sharedRegisterFileName)
    }

    private func ensureSharedRegisterLoaded() {
        let root = CellBase.documentRootPath
        if case .some(let loadedRoot) = sharedRegisterRoot, loadedRoot == root { return }
        // Stored names from another document root do not exist under this one.
        for (name, uuid) in durableSharedReferences
        where namedCellsDict[name] == uuid && cellInstanceDict[uuid] == nil {
            namedCellsDict[name] = nil
            reversedNamedCellsDict[uuid] = nil
        }
        sharedRegisterRoot = .some(root)
        durableSharedReferences = [:]
        sharedRegisterUnreadable = false
        sharedRegisterExists = false
        guard let url = Self.sharedRegisterURL(),
              FileManager.default.fileExists(atPath: url.path) else {
            return
        }
        sharedRegisterExists = true
        do {
            durableSharedReferences = try JSONDecoder().decode(
                [String: String].self,
                from: Data(contentsOf: url)
            )
        } catch {
            sharedRegisterUnreadable = true
            CellBase.diagnosticLog(
                "Shared cell register unreadable at \(url.path): \(error); refusing to create or rewrite",
                domain: .resolver
            )
            return
        }
        applyStoredSharedNames()
    }

    private func applyStoredSharedNames() {
        for (name, uuid) in durableSharedReferences where nameIsHeldByStoredCell(name) {
            if let previous = namedCellsDict[name], previous != uuid {
                // A live Cell keeps its name until it leaves memory.
                guard cellInstanceDict[previous] == nil else { continue }
                reversedNamedCellsDict[previous] = nil
            }
            namedCellsDict[name] = uuid
            reversedNamedCellsDict[uuid] = name
        }
    }

    private func saveSharedRegister() throws {
        guard let url = Self.sharedRegisterURL() else { return }
        guard sharedRegisterUnreadable == false else { throw DurableRegisterError.unreadable }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(durableSharedReferences).write(to: url, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sharedRegisterExists = true
        } catch {
            throw DurableRegisterError.writeFailed(error)
        }
    }

    /// Only an explicitly ephemeral resolve may use a name that also has a
    /// stored Cell; it never touches the stored mapping.
    private func nameIsHeldByStoredCell(_ name: String) -> Bool {
        durableSharedReferences[name] != nil
            && namedCellResolves[name]?.cellPersistancy != .ephemeral
    }

    private func isPersistentShared(_ name: String) -> Bool {
        guard let resolve = namedCellResolves[name] else { return false }
        return resolve.cellScope == .scaffoldUnique && resolve.cellPersistancy == .persistant
    }

    func setSharedRegisterMustExist(_ mustExist: Bool) {
        sharedRegisterMustExist = mustExist
    }

    /// Creates the register for a new scaffold, or adopts the names the host has
    /// restored so far. An existing register is left as it is.
    func provisionSharedRegister() throws {
        ensureSharedRegisterLoaded()
        guard sharedRegisterUnreadable == false else { throw DurableRegisterError.unreadable }
        guard sharedRegisterExists == false else { return }
        let previous = durableSharedReferences
        for (name, uuid) in namedCellsDict where isPersistentShared(name) {
            durableSharedReferences[name] = uuid
        }
        do {
            try saveSharedRegister()
        } catch {
            durableSharedReferences = previous
            throw error
        }
    }

    /// True when the resolver knows which shared Cells are stored, so that an
    /// unknown name really means "never created".
    func sharedRegisterAllowsNewCells() -> Bool {
        ensureSharedRegisterLoaded()
        guard sharedRegisterUnreadable == false else { return false }
        return sharedRegisterExists || sharedRegisterMustExist == false || Self.sharedRegisterURL() == nil
    }

    /// Records a stored shared Cell. On failure the caller must undo the live
    /// registration. A name that already has a stored Cell is never moved.
    func recordStoredSharedCell(uuid: String, name: String) throws {
        ensureSharedRegisterLoaded()
        if let existing = durableSharedReferences[name] {
            guard existing == uuid else { throw AuditorError.nameHeldByStoredCell }
            return
        }
        durableSharedReferences[name] = uuid
        do {
            try saveSharedRegister()
        } catch {
            durableSharedReferences[name] = nil
            throw error
        }
    }

    /// Adopts host-restored names of persistent shared Cells. Adds only.
    private func adoptSharedNamesFromHost() {
        guard sharedRegisterUnreadable == false,
              sharedRegisterExists || sharedRegisterMustExist == false else { return }
        let missing = namedCellsDict.filter { isPersistentShared($0.key) && durableSharedReferences[$0.key] == nil }
        guard missing.isEmpty == false else { return }
        durableSharedReferences.merge(missing) { stored, _ in stored }
        do {
            try saveSharedRegister()
        } catch {
            missing.keys.forEach { durableSharedReferences[$0] = nil }
            CellBase.diagnosticLog("Shared cell register not written: \(error)", domain: .resolver)
        }
    }

    /// Gives a new shared Cell its name. For a stored Cell the name is on disk
    /// before anyone can look the Cell up. One actor call, so no other requester
    /// can see a Cell whose name was not saved.
    func registerNewSharedCell(_ cell: Emit, name: String, stored: Bool) throws {
        ensureSharedRegisterLoaded()
        if let existing = namedCellsDict[name], existing != cell.uuid,
           stored || cellInstanceDict[existing] != nil {
            throw AuditorError.registerAtAlreadyTakenEndpoint
        }
        if stored {
            try recordStoredSharedCell(uuid: cell.uuid, name: name)
        }
        try registerReference(cell, endpoint: name)
    }

    /// Removes a shared name from memory and disk. The caller has authorized it.
    func removeSharedName(_ name: String) throws {
        ensureSharedRegisterLoaded()
        if let stored = durableSharedReferences[name] {
            durableSharedReferences[name] = nil
            do {
                try saveSharedRegister()
            } catch {
                durableSharedReferences[name] = stored
                throw error
            }
        }
        if let uuid = namedCellsDict[name] {
            namedCellsDict[name] = nil
            reversedNamedCellsDict[uuid] = nil
            cellInstanceDict[uuid] = nil
        }
    }

    /// The Cell's stored data was deleted on purpose (its own lifetime ran out,
    /// or its owner asked). Its names go with it, or they would point at nothing.
    func forgetDeletedCell(uuid: String) {
        ensureSharedRegisterLoaded()
        ensureDurableRegisterLoaded()
        for (name, stored) in durableSharedReferences where stored == uuid {
            do {
                try removeSharedName(name)
            } catch {
                CellBase.diagnosticLog("Shared cell register not written after deletion: \(error)", domain: .resolver)
            }
        }
        var changed = false
        for (identityUUID, names) in personalCellReferenceDict {
            for (name, mapped) in names where mapped == uuid {
                personalCellReferenceDict[identityUUID]?[name] = nil
            }
            if personalCellReferenceDict[identityUUID]?.isEmpty == true {
                personalCellReferenceDict[identityUUID] = nil
            }
        }
        for (identityUUID, names) in durablePersonalReferences {
            for (name, mapped) in names where mapped == uuid {
                durablePersonalReferences[identityUUID]?[name] = nil
                changed = true
            }
            if durablePersonalReferences[identityUUID]?.isEmpty == true {
                durablePersonalReferences[identityUUID] = nil
            }
        }
        guard changed else { return }
        do {
            try saveDurableRegister()
        } catch {
            CellBase.diagnosticLog("Owner-bound cell register not written after deletion: \(error)", domain: .resolver)
        }
    }

    func registerReference(_ cell: Emit, endpoint: String? = nil) throws {
        ensureSharedRegisterLoaded()
        if let endpoint, let stored = durableSharedReferences[endpoint],
           stored != cell.uuid, nameIsHeldByStoredCell(endpoint) {
            throw AuditorError.nameHeldByStoredCell
        }
        let refCount = cellInstanceDict[cell.uuid]?.increment()
        if refCount == nil {
            try makeLive(cell)
            if let endpoint = endpoint {
                try register(name: endpoint, for: cell.uuid)
            }
        }
    }

    /// Registers a Cell just decoded from storage and returns the one live
    /// instance for its UUID. When another load registered first, that instance
    /// is returned and the decoded one must be dropped: two live copies would
    /// each have their own members, revocations and pending writes.
    ///
    /// Nil when the Cell has been stored since it was read (`readAt`). The
    /// decoded one is then outdated, and the caller must read again.
    func registerLoadedReference(_ cell: Emit, endpoint: String? = nil, readAt writeCount: UInt64) throws -> Emit? {
        if cellInstanceDict[cell.uuid] == nil,
           StoredCellOrder.shared.makeLive(cell, uuid: cell.uuid, readAt: writeCount) == false {
            return nil
        }
        try registerReference(cell, endpoint: endpoint)
        return cellInstanceDict[cell.uuid]?.emit ?? cell
    }

    /// The only way into `cellInstanceDict`. Throws for an instance that was
    /// unloaded and has since been replaced by a newer one.
    private func makeLive(_ cell: Emit) throws {
        if cell.persistancy == .persistant, StoredCellOrder.shared.makeLive(cell, uuid: cell.uuid) == false {
            throw AuditorError.personalInstanceAlreadyRegistered
        }
        cellInstanceDict[cell.uuid] = CellInstanceWrapper(emit: cell)
    }

    /// Atomically installs a previously validated persisted shared Cell under
    /// its manifest endpoint. Unlike the legacy `registerReference`, this also
    /// repairs the name mapping when the UUID is already known, and it never
    /// replaces a live endpoint or an in-memory instance with an ambiguous
    /// decoded object.
    func registerPersistedNamedReference(_ cell: Emit, endpoint: String, readAt writeCount: UInt64) throws {
        ensureSharedRegisterLoaded()
        if let existingUUID = namedCellsDict[endpoint], existingUUID != cell.uuid {
            throw AuditorError.registerAtAlreadyTakenEndpoint
        }
        if let existingEndpoint = reversedNamedCellsDict[cell.uuid],
           existingEndpoint != endpoint {
            throw AuditorError.registerAtAlreadyTakenEndpoint
        }
        if let existing = cellInstanceDict[cell.uuid], existing.emit !== cell {
            throw AuditorError.persistedInstanceAlreadyRegistered
        }
        // Stored again since it was read: the candidate is outdated.
        if cellInstanceDict[cell.uuid] == nil,
           StoredCellOrder.shared.makeLive(cell, uuid: cell.uuid, readAt: writeCount) == false {
            throw AuditorError.persistedInstanceAlreadyRegistered
        }
        try recordStoredSharedCell(uuid: cell.uuid, name: endpoint)
        if cellInstanceDict[cell.uuid] == nil {
            try makeLive(cell)
        }
        namedCellsDict[endpoint] = cell.uuid
        reversedNamedCellsDict[cell.uuid] = endpoint
    }

    func canRegisterPersistedNamedReference(uuid: String, endpoint: String) -> Bool {
        ensureSharedRegisterLoaded()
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
                // Leaving memory is not removal: a stored Cell keeps its name.
                if let name = reversedNamedCellsDict[uuid], nameIsHeldByStoredCell(name) == false {
                    namedCellsDict[name] = nil
                    reversedNamedCellsDict[uuid] = nil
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
        guard nameIsHeldByStoredCell(name) == false else { return }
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
                try makeLive(cell)
            }
            return
        }

        if personalCellReferenceDict[identity.uuid] == nil {
            guard cellInstanceDict[cell.uuid] == nil else {
                throw AuditorError.personalInstanceAlreadyRegistered
            }
            try makeLive(cell)
            personalCellReferenceDict[identity.uuid] = [endpoint: cell.uuid]
            return
        }

        if let registered = cellInstanceDict[cell.uuid] {
            guard registered.emit === cell else {
                throw AuditorError.personalInstanceAlreadyRegistered
            }
            _ = cellInstanceDict[cell.uuid]?.increment()
        } else {
            try makeLive(cell)
        }

        personalCellReferenceDict[identity.uuid]?[endpoint] = cell.uuid
    }
    

    func celluuid(for name: String) -> String? {
        ensureSharedRegisterLoaded()
        return self.namedCellsDict[ name]
    }
    
    func cellname(for uuid: String) -> String? {
        ensureSharedRegisterLoaded()
        return self.reversedNamedCellsDict[uuid]
    }
    
    
    func loadCellInstance(forEndpoint endpoint: String) -> Emit? {
        ensureSharedRegisterLoaded()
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
        ensureSharedRegisterLoaded()
        // The host may have restored the name before it registered the resolve.
        if isPersistentShared(resolve.name), namedCellsDict[resolve.name] != nil {
            adoptSharedNamesFromHost()
        }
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
        ensureSharedRegisterLoaded()
        return namedCellsDict
    }
    
    /// Host-restored names. A name with a stored Cell keeps that Cell whatever
    /// the host table says, so a stale or partial table cannot orphan it.
    func setNamedCells(_ namedCells: [String: String]) {
        ensureSharedRegisterLoaded()
        self.namedCellsDict = namedCells
        self.reversedNamedCellsDict = [String : String]()
        for (name, uuid) in namedCells {
            self.reversedNamedCellsDict[uuid] = name
        }
        for (name, uuid) in durableSharedReferences where nameIsHeldByStoredCell(name) {
            if let replaced = namedCellsDict[name], replaced != uuid {
                reversedNamedCellsDict[replaced] = nil
                CellBase.diagnosticLog(
                    "Host table maps \(name) to \(replaced), but \(uuid) is stored under that name; keeping the stored Cell",
                    domain: .resolver
                )
            }
            namedCellsDict[name] = uuid
            reversedNamedCellsDict[uuid] = name
        }
        adoptSharedNamesFromHost()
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
        sharedRegisterRoot = nil
        durableSharedReferences.removeAll(keepingCapacity: false)
        sharedRegisterUnreadable = false
        sharedRegisterExists = false
        sharedRegisterMustExist = false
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
