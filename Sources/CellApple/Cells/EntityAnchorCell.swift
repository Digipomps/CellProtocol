// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

//
//  EntityAnchorCell.swift
//  CellProtocol
//
//  Created by Kjetil Hustveit on 27/05/2025.
//
@_spi(HAVENRuntime) import CellBase
import Foundation

private actor SignedAgreementCommitGate {
    private var isHeld = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func withExclusiveAccess<T>(_ operation: () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await operation()
    }

    private func acquire() async {
        guard isHeld else {
            isHeld = true
            return
        }
        await withCheckedContinuation { waiters.append($0) }
    }

    private func release() {
        guard !waiters.isEmpty else {
            isHeld = false
            return
        }
        waiters.removeFirst().resume()
    }
}


public class EntityAnchorCell: GeneralCell {
    static let storageFilename = "keypathstorage.json"
    static let authorityJournalFilename = "entity-authority-journal.json"
    private var storage: Entity
    private let signedAgreementCommitGate = SignedAgreementCommitGate()
    private let flowPlacementGate = SignedAgreementCommitGate()
    private var authorityJournal = EntityAuthorityJournalDocument()
    private var persistenceFailureReason: String?
    private var legacySideFiles = Set<String>()
    private let authorityCommitGate = EntityAuthorityCommitGate()
   
    // Should  support set/get keypath and persistance of json
    
    required init(owner: Identity) async {
        self.storage = Entity() // hmmm...
        await super.init(owner: owner)
        await initialLoading()
        
        

        // Read storagejson - we may outsource persistence to a separate CS
        
        
        
        print("Initing Entity Anchor (Apple) cell for owner: \(owner.uuid)")
       
        
        try? await ensureRuntimeReady()
    }
    
    private func setupPermissions(owner: Identity) async  {
        self.agreementTemplate.ensureGrant("rw--", for: "person")
        for root in EntityTemplateRoots.openedRoots {
            self.agreementTemplate.ensureGrant("rw--", for: root)
        }
        self.agreementTemplate.ensureGrant("rw--", for: "purposes") // I think this is the one that should hold realations and Interests too?
        self.agreementTemplate.ensureGrant("rw--", for: "relations")
        self.agreementTemplate.ensureGrant("rw--", for: "agreements")
        self.agreementTemplate.ensureGrant("rw--", for: "signedAgreementEntity")
        self.agreementTemplate.ensureGrant("-w--", for: "signedAgreementEntity.commit")
        self.agreementTemplate.ensureGrant("rw--", for: "entityRepresentation")
        self.agreementTemplate.ensureGrant("r--s", for: "dataInventory")
        self.agreementTemplate.ensureGrant("rw--", for: "chronicle")
        self.agreementTemplate.ensureGrant("r---", for: "trace")
        // identityLinks is deliberately not in the template: a record there makes
        // another key act as the entity. Only the owner and whole same-entity
        // links reach it (EntityAnchorLinkGuard).
        self.agreementTemplate.ensureGrant("r---", for: "entityAuthority")
        self.agreementTemplate.ensureGrant("r---", for: "entityContactSchema")
        self.agreementTemplate.ensureGrant("r---", for: "entityRelationSchema")
        
        // This cell will only be accessed from it's owner so adding ggrants will not be necessary
        
    }
    
    /// Opens the roots declared by entity templates (EntityTemplateRoots). Unlike the
    /// `person` intercept, a refused write throws instead of answering nil.
    private func registerTemplateRootIntercepts(owner: Identity) async {
        for root in EntityTemplateRoots.openedRoots {
            await addInterceptForGet(requester: owner, key: root, getValueIntercept: { [weak self] keypath, requester in
                guard let self else { throw KeypathStorageErrors.denied }
                guard await self.validateAccess("r---", at: root, for: requester) else {
                    throw KeypathStorageErrors.denied
                }
                return try self.storage.get(keypath: keypath)
            })
            await addInterceptForSet(requester: owner, key: root, setValueIntercept: { [weak self] keypath, value, requester in
                guard let self else { throw KeypathStorageErrors.denied }
                guard await self.validateAccess("-w--", at: root, for: requester) else {
                    throw KeypathStorageErrors.denied
                }
                try self.storage.set(keypath: keypath, setValue: value)
                try await self.saveKeypathStorage(entity: self.storage)
                let payloadObject: Object = ["keypath": .string(keypath), "data": value]
                var flowElement = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
                flowElement.origin = self.uuid
                flowElement.topic = "entity"
                self.pushFlowElement(flowElement, requester: requester)
                return nil
            })
        }
    }

    private func setupKeys(owner: Identity) async  {
        await registerContracts(requester: owner)
        
        await addIntercept(requester: owner, intercept: { flowElement, requester in
//                print("Incoming flowElement to Keypath storage (PDS)") ...hmmm?
            return nil
        })

    await registerTemplateRootIntercepts(owner: owner)

    await addInterceptForGet(requester: owner, key: "person", getValueIntercept: {
        keypath, requester in
        if await self.validateAccess("r---", at: "person", for: requester) {
            return try self.storage.get(keypath: keypath)
            
        } else {
            throw KeypathStorageErrors.denied
        }
    })
        
        await addInterceptForGet(requester: owner, key: "proofs", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "proofs", for: requester) {
                return try self.storage.get(keypath: keypath)
                
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForGet(requester: owner, key: "identityLinks", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "identityLinks", for: requester) {
                return try self.identityLinksValue(for: keypath)
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForGet(requester: owner, key: "identityLinks.state", getValueIntercept: {
            _, requester in
            if await self.validateAccess("r---", at: "identityLinks", for: requester) {
                return try self.identityLinksValue(for: "identityLinks.state")
            }
            throw KeypathStorageErrors.denied
        })

        await addInterceptForGet(requester: owner, key: "trace", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "trace", for: requester) {
                do {
                    return try self.storage.get(keypath: keypath)
                } catch {
                    if keypath == EntityChangeTrace.rootKeypath { return .list([]) }
                    throw error
                }
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForGet(requester: owner, key: "agreements", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "agreements", for: requester) {
                do {
                    return try self.storage.get(keypath: keypath)
                } catch {
                    // Anchors created before 2026-09-26 carry the stub under a
                    // misspelt key ("agremments"); an empty root reads as empty.
                    if keypath == "agreements" { return .object(Object()) }
                    throw error
                }
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForGet(requester: owner, key: "chronicle", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "chronicle", for: requester) {
                return try self.storage.get(keypath: keypath)
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForGet(requester: owner, key: "entityAuthority", getValueIntercept: {
            _, requester in
            if await self.validateAccess("r---", at: "entityAuthority", for: requester) {
                return try await self.authorityCommitStateValue()
            }
            throw KeypathStorageErrors.denied
        })

        await addInterceptForGet(requester: owner, key: "entityContactSchema", getValueIntercept: {
            _, requester in
            guard await self.validateAccess("r---", at: "entityContactSchema", for: requester) else {
                throw KeypathStorageErrors.denied
            }
            return EntityValidatedContactRecordV1.schemaValue()
        })

        await addInterceptForGet(requester: owner, key: "entityRelationSchema", getValueIntercept: {
            _, requester in
            guard await self.validateAccess("r---", at: "entityRelationSchema", for: requester) else {
                throw KeypathStorageErrors.denied
            }
            return EntityRelationRecordV1.schemaValue()
        })

        await addInterceptForGet(requester: owner, key: "signedAgreementEntity", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "signedAgreementEntity", for: requester) {
                return try self.storage.get(keypath: keypath)
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForSet(requester: owner, key: "signedAgreementEntity.commit", setValueIntercept: { [weak self] _, value, requester in
            guard let self else { return .string("failure") }
            guard await self.validateAccess("-w--", at: "signedAgreementEntity.commit", for: requester),
                  self.storedOwnerIdentity.referencesSameSigningIdentity(as: requester),
                  await self.verifyRequesterIdentityControl(requester) else {
                throw KeypathStorageErrors.denied
            }
            return await self.signedAgreementCommitGate.withExclusiveAccess {
                await self.commitSignedAgreement(value: value, requester: requester)
            }
        })

        await addInterceptForGet(requester: owner, key: "entityRepresentation", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "entityRepresentation", for: requester) {
                return try self.storage.get(keypath: keypath)
            } else {
                throw KeypathStorageErrors.denied
            }
        })

        await addInterceptForGet(requester: owner, key: "dataInventory", getValueIntercept: {
            keypath, requester in
            if await self.validateAccess("r---", at: "dataInventory", for: requester) {
                return try self.storage.get(keypath: keypath)
            }
            throw KeypathStorageErrors.denied
        })
    
    await addInterceptForSet(requester: owner, key: "person", setValueIntercept:  { keypath, value, requester in
        if await self.validateAccess("-w--", at: "person", for: requester) {
//            print("Entity data set. Keypath: \(keypath) value: \(try value.jsonString())")
            try self.storage.set(keypath: keypath, setValue: value)
            try await self.saveKeypathStorage(entity: self.storage)
            // Send FeedItem notification
            
            let payloadObject:Object = ["keypath" : .string(keypath), "data" : value]
            
            
            let flowElement = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
        
            
            self.pushFlowElement(flowElement, requester: requester)
        }
        return nil
    })
    
	    await addInterceptForSet(requester: owner, key: "proofs", setValueIntercept:  { keypath, value, requester in
            guard await self.validateAccess("-w--", at: "proofs", for: requester) else {
                throw KeypathStorageErrors.denied
            }
            do {
//                print("Entity data set. Keypath: \(keypath) value: \(try value.jsonString())")
                try self.storage.set(keypath: keypath, setValue: value)
                try await self.saveKeypathStorage(entity: self.storage)
                // Send FlowElement notification
                
                let payloadObject:Object = ["keypath" : .string(keypath), "data" : value]
                var flowElement = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
                
                flowElement.origin = self.uuid
                flowElement.topic = "entity"
                self.pushFlowElement(flowElement, requester: requester)
            } catch {
                print("Set \(keypath) failed with error: \(error)")
            }
    
	        return nil
	    })

        await installFlowPlacementKeys(owner: owner)

        await addInterceptForSet(requester: owner, key: "identityLinks", setValueIntercept: { [weak self] keypath, value, requester in
            guard let self = self else { return nil }
            return await self.handleIdentityLinksSet(keypath: keypath, value: value, requester: requester)
        })
        for identityLinkAction in [
            "identityLinks.genesis",
            "identityLinks.approveEnrollment",
            "identityLinks.completeEnrollment",
            "identityLinks.admissionChallenge",
            "identityLinks.admit",
            "identityLinks.designateStatusAuthority",
            "identityLinks.statusList",
            "identityLinks.acceptStatus",
            "identityLinks.revoke"
        ] {
            await addInterceptForSet(requester: owner, key: identityLinkAction, setValueIntercept: { [weak self] keypath, value, requester in
                guard let self = self else { return nil }
                return await self.handleIdentityLinksSet(keypath: keypath, value: value, requester: requester)
            })
        }
        
        await addInterceptForSet(requester: owner, key: "relations", setValueIntercept:  {[weak self]  keypath, value, requester in
            guard let self = self else { return nil }
            guard await self.validateAccess("-w--", at: "relations", for: requester) else {
                throw KeypathStorageErrors.denied
            }
            try EntityValidatedContactRecordV1.rejectDirectMutation(to: keypath)
            try EntityRelationRecordV1.rejectDirectMutation(to: keypath, value: value)
                do {
//                    print("Entity data set. Keypath: \(keypath) value: \(try value.jsonString())")
                    // If keypath points to identities
                    // then check if it exists
                    // if not exists
                    // store identityId and new identity in a new entityId
                    let keypathArray = keypath.split(separator: ".")
                    if keypathArray.count > 1 {
                        let subkey = String(keypathArray[1])
                        switch subkey {
                        case "identities":
                            print("Got identities")
                            do {
                                _ = try self.storage.get(keypath: keypath) // Will throw if not found
                            } catch {
                                print("Entity get relations.identities failed with error: \(error)")
                                if case KeyPathError.notFound(let keypathError) = error {
                                    print("Keypath not found KeypathError: \(keypathError)")
                                    let identityUuid = String(keypathArray[keypathArray.count - 1])
                                    let entityUuid = UUID().uuidString
                                    
                                    do {
                                        try self.storage.set(.string(entityUuid), keypath: keypath)
                                        
                                        let entityKeypath = "relations.entities.\(entityUuid).identities.\(identityUuid)"
                                        try self.storage.set(value, keypath: entityKeypath) // We shhould check if it should be merged?
                                    } catch {
                                        print("Setting data in entity failed with error: \(error)")
                                    }
                                }
                            }
                            
                        
                        case "issuers":
                            print("Got issuers")
                            do {
                                _ = try self.storage.get(keypath: keypath) // Will throw if not found
                            } catch  KeyPathError.notFound(_) {
                                _ = try self.storage.set(value, keypath: keypath)
                            } catch {
                                print("Entity get relations.issuers failed with error: \(error)")
                            }
                            
                        default:
                            print("relations unknown subkey: \(subkey)")
                            try self.storage.set(keypath: keypath, setValue: value)
                        }
                        
                    }
                    
                    try await self.saveKeypathStorage(entity: self.storage)
                    // Send FlowElement notification
                    
                    let payloadObject:Object = ["keypath" : .string(keypath), "data" : value]
                    var flowElement = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
                    
                    flowElement.origin = self.uuid
                    flowElement.topic = "entity"
                    self.pushFlowElement(flowElement, requester: requester)
                } catch {
                    print("Set \(keypath) failed with error: \(error)")
                }
        
            return nil
        })
    await addIntercept(requester: owner, intercept: {
        flowElement, identity in
        var correlationId: String?
        var operation: String?
        do {
            CellBase.diagnosticLog(
                "EntityAnchor received flowElement title=\(flowElement.title) topic=\(flowElement.topic)",
                domain: .identity
            )

            guard case let  .object(paramObject) = flowElement.content else {
                throw SetValueError.paramErr
            }
            correlationId = try? paramObject["correlationId"]?.stringValue()
            operation = try? paramObject["operation"]?.stringValue()

            if operation == EntityBatchPersistEnvelope.operation {
                guard let envelopeValue = paramObject["envelope"] else {
                    throw SetValueError.noParamValue("envelope")
                }
                guard case let .object(envelopeObject) = envelopeValue else {
                    throw SetValueError.wrongParamType
                }
                let envelope = try EntityBatchPersistEnvelope(object: envelopeObject)
                let result = try await self.persistBatchEnvelope(envelope, requester: identity)

                var payloadObject: Object = [
                    "status": .string(result.receipt == nil ? "persisted" : "authority_committed"),
                    "schema": .string(envelope.schema),
                    "persistedPaths": .list(result.persistedPaths.map { .string($0) }),
                    "idempotentReplay": .bool(result.idempotentReplay)
                ]
                if let receipt = result.receipt {
                    payloadObject["commitReceipt"] = try receipt.valueType()
                }
                if let correlationId {
                    payloadObject["correlationId"] = .string(correlationId)
                }
                if let operation {
                    payloadObject["operation"] = .string(operation)
                }

                var response = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
                response.origin = self.uuid
                response.topic = flowElement.topic
                return response
            }

            guard let keypathValue = paramObject["keypath"] else {
                throw SetValueError.noParamValue("keypath")
            }
            guard case let .string(keypath) = keypathValue else {
                throw SetValueError.wrongParamType
            }

            guard let value = paramObject["value"] else {
                throw SetValueError.noParamValue("value")
            }

            // purpose://candidate.entitetsdata.no-write-without-owner-proof
            // A direct keypath write outside the batch path is still a write
            // into entity data. Nobody but a proven owner gets it.
            guard await self.requesterProvesOwnership(identity) else {
                throw EntityChangeTraceError.directWriteRequiresOwnerProof
            }
            try await self.set(keypath: keypath, value: value, tracedFor: identity)
            
            var payloadObject:Object = [
                "keypath" : .string(keypath),
                "data" : value,
                "status": .string("persisted")
            ]
            if let correlationId {
                payloadObject["correlationId"] = .string(correlationId)
            }
            if let operation {
                payloadObject["operation"] = .string(operation)
            }
            
            
            var response = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
            response.origin = self.uuid
            response.topic = flowElement.topic
            return response
            
            
        } catch {
            print("Feed item handling failed with error: \(error)")
            if correlationId != nil || operation != nil {
                var payloadObject = self.authorityCommitFailurePayload(error)
                if let correlationId {
                    payloadObject["correlationId"] = .string(correlationId)
                }
                if let operation {
                    payloadObject["operation"] = .string(operation)
                }
                var response = FlowElement(title: "PDS update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
                response.origin = self.uuid
                response.topic = flowElement.topic
                return response
            }
        }
        return flowElement // This may be good for debugging
    })
    
    await addInterceptForGet(requester: owner, key: "reloadStorage", getValueIntercept: {
        keypath, requester in
        if await self.validateAccess("--x-", at: "reloadStorage", for: requester) {
            try await self.reloadStorage()
            return .string("reloaded")
        } else {
            throw KeypathStorageErrors.denied
        }
    })
        
        
        await addInterceptForGet(requester: owner, key: "relations", getValueIntercept: {
            [weak self] keypath, requester in
            guard let self = self else { return .string("error")}
            // TODO: fix weak self
                if let value = try await self.get(keypath: keypath) {
                    return value
                }
                throw KeypathStorageErrors.notFound
            
        })
        print("*********** Finished setup keys in Entity Anchor ***********")
    }

    private func registerContracts(requester: Identity) async {
        let storedValue = Self.storedValueSchema()
        let identityLinkResult = ExploreContract.oneOfSchema(
            options: [ExploreContract.schema(type: "object"), ExploreContract.schema(type: "string")],
            description: "Returns identity-link state/result metadata or an error string."
        )
        let identityLinkEffect = ExploreContract.flowEffect(trigger: .set, topic: "entity.identityLinks", contentType: "object")

        await registerExploreContract(requester: requester, key: "person", method: .set, input: storedValue, returns: .null, permissions: ["-w--"], required: false, description: .string("Stores owner entity person data."))
        await registerExploreContract(requester: requester, key: "person", method: .get, input: .null, returns: storedValue, permissions: ["r---"], required: false, description: .string("Reads owner entity person data."))
        for root in EntityTemplateRoots.openedRoots {
            await registerExploreContract(requester: requester, key: root, method: .set, input: storedValue, returns: .null, permissions: ["-w--"], required: false, description: .string("Stores owner entity data under a root opened by an entity template (EntityTemplateRoots)."))
            await registerExploreContract(requester: requester, key: root, method: .get, input: .null, returns: storedValue, permissions: ["r---"], required: false, description: .string("Reads owner entity data under a root opened by an entity template (EntityTemplateRoots)."))
        }
        await registerExploreContract(requester: requester, key: "proofs", method: .set, input: storedValue, returns: .null, permissions: [], required: false, description: .string("Stores owner-only proof data."))
        await registerExploreContract(requester: requester, key: "proofs", method: .get, input: .null, returns: storedValue, permissions: [], required: false, description: .string("Reads owner-only proof data."))
        await registerExploreContract(requester: requester, key: "relations", method: .set, input: storedValue, returns: .null, permissions: ["-w--"], required: false, description: .string("Stores owner entity relation data."))
        await registerExploreContract(requester: requester, key: "relations", method: .get, input: .null, returns: storedValue, permissions: ["r---"], required: false, description: .string("Reads owner entity relation data."))
        await registerExploreContract(requester: requester, key: "trace", method: .get, input: .null, returns: ExploreContract.schema(type: "array"), permissions: ["r---"], required: false, description: .string("Reads the owner entity change trace: one entry per accepted batchPersist or direct write — signer, keypaths, purpose, model, receipt."))
        await registerExploreContract(requester: requester, key: "chronicle", method: .get, input: .null, returns: storedValue, permissions: ["r---"], required: false, description: .string("Reads the owner entity chronicle."))
        await registerExploreContract(requester: requester, key: "entityAuthority", method: .get, input: .null, returns: ExploreContract.schema(type: "object"), permissions: ["r---"], required: false, description: .string("Reads the signed Entity authority epoch, revision, head hash, and declared durability boundary."))
        await registerExploreContract(requester: requester, key: "entityContactSchema", method: .get, input: .null, returns: EntityValidatedContactRecordV1.schemaExploreReturn(), permissions: ["r---"], required: true, description: .string("Reads the value-free, fail-closed schema for owner-signed validated contact persistence."))
        await registerExploreContract(requester: requester, key: "entityRelationSchema", method: .get, input: .null, returns: ExploreContract.schema(type: "object"), permissions: ["r---"], required: false, description: .string("Reads the value-free schema for relation records (relations.records.<id>) and their chronicle events. No raw contact values are admitted there."))
        await registerExploreContract(requester: requester, key: "signedAgreementEntity", method: .get, input: .null, returns: storedValue, permissions: ["r---"], required: false, description: .string("Reads signed Agreement entity data."))
        await registerExploreContract(
            requester: requester,
            key: "signedAgreementEntity.commit",
            method: .set,
            input: Self.signedAgreementCommitSchema(),
            returns: Self.signedAgreementCommitResultSchema(),
            permissions: ["-w--"],
            required: true,
            description: .string("Verifies and immutably persists an owner-signed Contract, then returns an owner-signed read-after-write receipt.")
        )
        await registerExploreContract(requester: requester, key: "entityRepresentation", method: .get, input: .null, returns: storedValue, permissions: ["r---"], required: false, description: .string("Reads the owner entity representation."))
        await registerExploreContract(requester: requester, key: "dataInventory", method: .get, input: .null, returns: ExploreContract.schema(type: "object"), permissions: ["r---"], required: false, description: .string("Reads the private owner-signed inventory of authorized data representations. Updates are committed through the owner-authorized Entity authority journal."))
        await registerExploreContract(requester: requester, key: "identityLinks", method: .set, input: storedValue, returns: identityLinkResult, permissions: ["-w--"], required: false, flowEffects: [identityLinkEffect], description: .string("Stores identity-link state below the owner entity."))
        await registerExploreContract(requester: requester, key: "identityLinks", method: .get, input: .null, returns: identityLinkResult, permissions: ["r---"], required: false, description: .string("Reads identity-link state below the owner entity."))
        await registerExploreContract(requester: requester, key: "identityLinks.state", method: .get, input: .null, returns: identityLinkResult, permissions: ["r---"], required: false, description: .string("Reads normalized identity-link runtime state."))
        await registerExploreContract(requester: requester, key: "identityLinks.genesis", method: .set, input: ExploreContract.oneOfSchema(options: [ExploreContract.schema(type: "string"), ExploreContract.objectSchema(properties: ["trigger": ExploreContract.schema(type: "string")], requiredKeys: [])]), returns: identityLinkResult, permissions: ["-w--"], required: true, flowEffects: [identityLinkEffect], description: .string("Seals the anchor to the requesting owner identity. Irreversible; refused once sealed."))
        await registerExploreContract(requester: requester, key: "identityLinks.approveEnrollment", method: .set, input: ExploreContract.schema(type: "object"), returns: identityLinkResult, permissions: ["-w--"], required: true, flowEffects: [identityLinkEffect], description: .string("Approves a cryptographically bound identity enrollment."))
        await registerExploreContract(requester: requester, key: "identityLinks.completeEnrollment", method: .set, input: ExploreContract.schema(type: "object"), returns: identityLinkResult, permissions: ["-w--"], required: true, flowEffects: [identityLinkEffect], description: .string("Completes a previously approved identity enrollment."))
        await registerExploreContract(requester: requester, key: "identityLinks.admissionChallenge", method: .set, input: .null, returns: identityLinkResult, permissions: ["-w--"], required: false, description: .string("Issues a one-time challenge for presenting a link credential made on another host."))
        await registerExploreContract(requester: requester, key: "identityLinks.admit", method: .set, input: ExploreContract.schema(type: "object"), returns: identityLinkResult, permissions: ["-w--"], required: false, flowEffects: [identityLinkEffect], description: .string("Admits a key that shows a same-entity link credential issued by this entity on another host."))
        await registerExploreContract(requester: requester, key: "identityLinks.designateStatusAuthority", method: .set, input: .null, returns: identityLinkResult, permissions: ["-w--"], required: false, description: .string("The owner key points out this host's status key as the one that signs the entity's link status lists."))
        await registerExploreContract(requester: requester, key: "identityLinks.statusList", method: .set, input: .null, returns: identityLinkResult, permissions: ["-w--"], required: false, description: .string("Issues a signed list of the link credentials the entity stands by right now."))
        await registerExploreContract(requester: requester, key: "identityLinks.acceptStatus", method: .set, input: ExploreContract.schema(type: "object"), returns: identityLinkResult, permissions: ["-w--"], required: false, description: .string("Takes a signed link status list issued where the entity's links are kept. Links admitted from other hosts are usable only while one is at most ten minutes old."))
        await registerExploreContract(requester: requester, key: "identityLinks.revoke", method: .set, input: ExploreContract.oneOfSchema(options: [ExploreContract.schema(type: "string"), ExploreContract.objectSchema(properties: ["linkID": ExploreContract.schema(type: "string")], requiredKeys: ["linkID"])]), returns: identityLinkResult, permissions: ["-w--"], required: true, flowEffects: [identityLinkEffect], description: .string("Revokes an exact identity link."))
        await registerExploreContract(requester: requester, key: "reloadStorage", method: .get, input: .null, returns: ExploreContract.schema(type: "string"), permissions: [], required: false, description: .string("Legacy owner-only compatibility trigger that reloads persisted storage."))
        let flowPlacementResult = ExploreContract.schema(type: "object", description: "Flow placement state: sources, venues and the decision for each source and purpose.")
        let flowPlacementEffect = ExploreContract.flowEffect(trigger: .set, topic: FlowPlacementLedger.flowTopic, contentType: "object")
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.state, method: .get, input: .null, returns: flowPlacementResult, permissions: ["r---"], required: false, description: .string("Reads the entity's Flow sources, its runtimes and where each source is consumed. Owner or same-entity linked identity only."))
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.sourcesAdd, method: .set, input: ExploreContract.schema(type: "object", description: "A FlowSource, a list of them, or {linkCompletion, host, purposes, topics?}."), returns: flowPlacementResult, permissions: ["-w--"], required: false, flowEffects: [flowPlacementEffect], description: .string("Adds Flow sources the entity has access to. Placement never grants access."))
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.sourcesRemove, method: .set, input: ExploreContract.objectSchema(properties: ["sourceID": ExploreContract.schema(type: "string")], requiredKeys: ["sourceID"]), returns: flowPlacementResult, permissions: ["-w--"], required: false, flowEffects: [flowPlacementEffect], description: .string("Removes a Flow source."))
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.venuesReport, method: .set, input: ExploreContract.schema(type: "object", description: "A FlowVenue; expires within 24 hours unless reported again."), returns: flowPlacementResult, permissions: ["-w--"], required: false, flowEffects: [flowPlacementEffect], description: .string("A runtime of the entity reports itself as a place to consume Flow."))
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.venuesWithdraw, method: .set, input: ExploreContract.objectSchema(properties: ["venueID": ExploreContract.schema(type: "string")], requiredKeys: ["venueID"]), returns: flowPlacementResult, permissions: ["-w--"], required: false, flowEffects: [flowPlacementEffect], description: .string("A runtime withdraws itself as a place to consume Flow."))
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.subscriptionsAdd, method: .set, input: ExploreContract.objectSchema(properties: ["sourceID": ExploreContract.schema(type: "string"), "venueID": ExploreContract.schema(type: "string"), "purposes": ExploreContract.schema(type: "list")], requiredKeys: ["sourceID", "venueID", "purposes"]), returns: flowPlacementResult, permissions: ["-w--"], required: false, flowEffects: [flowPlacementEffect], description: .string("Sets up that one more of the entity's runtimes follows a source, beside the default placement. Grants no access."))
        await registerExploreContract(requester: requester, key: FlowPlacementLedger.subscriptionsRemove, method: .set, input: ExploreContract.objectSchema(properties: ["sourceID": ExploreContract.schema(type: "string"), "venueID": ExploreContract.schema(type: "string")], requiredKeys: ["sourceID", "venueID"]), returns: flowPlacementResult, permissions: ["-w--"], required: false, flowEffects: [flowPlacementEffect], description: .string("Stops a runtime from following a source."))
    }

    private static func storedValueSchema() -> ValueType {
        ExploreContract.oneOfSchema(
            options: [
                ExploreContract.schema(type: "object"),
                ExploreContract.schema(type: "list"),
                ExploreContract.schema(type: "string"),
                ExploreContract.schema(type: "bool"),
                ExploreContract.schema(type: "integer"),
                ExploreContract.schema(type: "float"),
                ExploreContract.schema(type: "data"),
                ExploreContract.schema(type: "flowElement"),
                ExploreContract.schema(type: "keyValue"),
                ExploreContract.schema(type: "setValueState"),
                ExploreContract.schema(type: "setValueResponse"),
                ExploreContract.schema(type: "cellConfiguration"),
                ExploreContract.schema(type: "cellReference"),
                ExploreContract.schema(type: "verifiableCredential"),
                ExploreContract.schema(type: "identity"),
                ExploreContract.schema(type: "connectContext"),
                ExploreContract.schema(type: "connectState"),
                ExploreContract.schema(type: "contractState"),
                ExploreContract.schema(type: "signData"),
                ExploreContract.schema(type: "signature"),
                ExploreContract.schema(type: "agreementPayload"),
                ExploreContract.schema(type: "description"),
                ExploreContract.schema(type: "cell"),
                .null
            ],
            description: "A supported persisted Entity ValueType."
        )
    }

    private static func signedAgreementCommitSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "contract": ExploreContract.schema(type: "object"),
                "metadata": ExploreContract.schema(type: "object"),
                "credentialReceipts": ExploreContract.listSchema(item: ExploreContract.schema(type: "object"))
            ],
            requiredKeys: ["contract"],
            description: "Owner-signed Contract plus public-safe metadata and verifier-signed VC evaluation receipts."
        )
    }

    private static func signedAgreementCommitResultSchema() -> ValueType {
        ExploreContract.objectSchema(
            properties: [
                "status": ExploreContract.schema(type: "string"),
                "record": ExploreContract.schema(type: "object"),
                "receipt": ExploreContract.schema(type: "object"),
                "error": ExploreContract.schema(type: "string")
            ],
            requiredKeys: ["status"],
            description: "Persisted/conflict/error result. Persisted results include the verified record and signed commit receipt."
        )
    }

    private func commitSignedAgreement(value: ValueType, requester: Identity) async -> ValueType {
        do {
            let request = try SignedAgreementEntityCommitRequest.from(value: value)
            let expectedDomain = SignedAgreementEntitySupport.ownerEntityDomain(for: storedOwnerIdentity)
            guard await request.contract.verifyAuthorizationBinding(
                expectedIssuer: storedOwnerIdentity,
                expectedSubject: storedOwnerIdentity,
                expectedDomain: expectedDomain
            ) else {
                throw SignedAgreementEntityCommitError.invalidContract
            }
            if request.credentialReceipts.isEmpty {
                guard SignedAgreementEntitySupport.credentialReceiptsAreBound(
                    request: request,
                    expectedVerifier: storedOwnerIdentity
                ) else {
                    throw SignedAgreementEntityCommitError.invalidCredentialReceipt
                }
            } else {
                guard let resolver = CellBase.defaultCellResolver,
                      let verifierCell = try? await resolver.cellAtEndpoint(
                        endpoint: TrustedIssuerEvaluationReceipt.verifierEndpoint,
                        requester: requester
                      ),
                      let verifierOwner = try? await verifierCell.getOwner(requester: requester),
                      SignedAgreementEntitySupport.credentialReceiptsAreBound(
                        request: request,
                        expectedVerifier: verifierOwner
                      ) else {
                    throw SignedAgreementEntityCommitError.invalidCredentialReceipt
                }
            }

            let contractHash = try SignedAgreementEntitySupport.contractHash(request.contract)
            let contentHash = try SignedAgreementEntitySupport.immutableContentHash(
                request: request,
                contractHash: contractHash
            )
            let recordKeypath = "signedAgreementEntity.records.\(request.contract.uuid)"
            let record: Object
            if let existing = try? storage.get(keypath: recordKeypath),
               case let .object(existingRecord) = existing {
                guard case let .string(existingContentHash)? = existingRecord["immutableContentHash"],
                      existingContentHash == contentHash else {
                    throw SignedAgreementEntityCommitError.immutableRecordConflict
                }
                record = existingRecord
            } else {
                let newRecord = try SignedAgreementEntitySupport.recordObject(
                    request: request,
                    contractHash: contractHash
                )
                try storage.set(keypath: recordKeypath, setValue: .object(newRecord))
                record = newRecord
            }

            let expectedRecordHash = try SignedAgreementEntitySupport.recordHash(record)
            let receipt = try await SignedAgreementEntityCommitReceipt.issue(
                recordID: request.contract.uuid,
                entityKeypath: recordKeypath,
                entityOwner: requester,
                contractHash: contractHash,
                recordHash: expectedRecordHash
            )
            let receiptKeypath = "signedAgreementEntity.receipts.\(receipt.receiptID)"
            try storage.set(keypath: receiptKeypath, setValue: .object(receipt.asObject()))
            try await saveKeypathStorage(entity: storage)
            let persistedStorage = try await loadKeypathStorage()
            guard case let .object(persistedRecord) = try persistedStorage.get(keypath: recordKeypath),
                  try SignedAgreementEntitySupport.recordHash(persistedRecord) == expectedRecordHash,
                  case let .object(persistedReceiptObject) = try persistedStorage.get(keypath: receiptKeypath) else {
                throw SignedAgreementEntityCommitError.readAfterWriteMismatch
            }
            let persistedReceipt = try SignedAgreementEntityCommitReceipt.from(object: persistedReceiptObject)
            guard persistedReceipt.verifySignature(),
                  persistedReceipt.recordHash == expectedRecordHash else {
                throw SignedAgreementEntityCommitError.readAfterWriteMismatch
            }
            storage = persistedStorage

            return .object([
                "status": .string("persisted"),
                "record": .object(record),
                "receipt": .object(persistedReceiptObject)
            ])
        } catch SignedAgreementEntityCommitError.immutableRecordConflict {
            return .object([
                "status": .string("conflict"),
                "error": .string("immutable_record_conflict")
            ])
        } catch {
            return .object([
                "status": .string("error"),
                "error": .string(String(describing: error))
            ])
        }
    }
    
    private func initialLoading() async {
        do {
            let loadedStorage = try await self.loadKeypathStorage()
            let loadedJournal = try await self.loadAuthorityJournalIfPresent()
            try loadedJournal.validateStructure()
            guard try loadedJournal.verifyReceipts(authority: storedOwnerIdentity) else {
                throw EntityAuthorityCommitError.journalCorrupt("authority_receipt_signature")
            }
            let recoveredStorage = try loadedJournal.replay(on: loadedStorage)
            self.authorityJournal = loadedJournal
            self.storage = recoveredStorage
            self.persistenceFailureReason = nil
            if try legacySideFiles.contains(Self.storageFilename) ||
                (Self.canonicalEntityData(recoveredStorage) != Self.canonicalEntityData(loadedStorage)) {
                try await self.writeKeypathStorage(entity: recoveredStorage)
            }
            if legacySideFiles.contains(Self.authorityJournalFilename) {
                try await self.writeAuthorityJournal(loadedJournal)
            }
        } catch {
            if Self.isMissingFile(error) {
                let stubsEntity: Object = ["person" : .object(Object()), "relations" : .object(Object()), "proofs" : .object(Object()), "identityLinks" : .object(Object()), "dataInventory" : .object(Object()), "agreements" : .object(Object()),  "chronicle" : .object(Object())]
                do {
                    let existingJournal = try await self.loadAuthorityJournalIfPresent()
                    try existingJournal.validateStructure()
                    guard try existingJournal.verifyReceipts(authority: storedOwnerIdentity) else {
                        throw EntityAuthorityCommitError.journalCorrupt("authority_receipt_signature")
                    }
                    let recoveredStorage = try existingJournal.replay(on: stubsEntity)
                    try await self.writeKeypathStorage(entity: recoveredStorage)
                    if legacySideFiles.contains(Self.authorityJournalFilename) {
                        try await self.writeAuthorityJournal(existingJournal)
                    }
                    self.authorityJournal = existingJournal
                    self.storage = recoveredStorage
                    self.persistenceFailureReason = nil
                } catch {
                    self.persistenceFailureReason = String(describing: error)
                    CellBase.diagnosticLog("Could not initialize EntityAnchor storage", domain: .identity)
                }
            } else {
                self.persistenceFailureReason = String(describing: error)
                CellBase.diagnosticLog("EntityAnchor storage validation failed; existing files were not overwritten", domain: .identity)
            }
        }
    }
    
    enum CodingKeys: CodingKey {
        case storage
        case cell
    }
    
    required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let tempStorage = try container.decodeIfPresent(Entity.self, forKey: .storage)
        if let tmpStorage = tempStorage {
            self.storage = tmpStorage
        } else {
            self.storage = Entity()
        }
        try super.init(from: decoder)
        
    }

    public override func installCellRuntimeBindingsForAccess() async throws {
        let bindingOwner = storedOwnerIdentity
        await initialLoading()
        await setupPermissions(owner: bindingOwner)
        await setupKeys(owner: bindingOwner)
        await restoreIdentityLinkRegistry()
    }

    /// Resolveren spør `IdentityLinkRegistry` ved hvert oppslag; det må speile det som ligger i lageret.
    private func restoreIdentityLinkRegistry() async {
        // The owner key is one of the entity's whole keys (agreements follow the
        // entity). Everything this anchor writes to the registry is written
        // under that key: an anchor for another key under the same UUID, or for
        // an owner that shows no signing key, changes nothing there.
        guard let ownerKey = linkRegistryOwner else { return }
        guard let recordsValue = try? storage.get(keypath: "identityLinks.records"),
              case let .object(recordsObject) = recordsValue else {
            await IdentityLinkRegistry.shared.restore(owner: ownerKey, records: [])
            return
        }
        let seal = loadGenesisSeal()
        let records = recordsObject.values
            .compactMap { try? decodeValue($0, as: IdentityLinkRecord.self) }
            .filter { record in
                // A genesis link is honoured only while its seal verifies against
                // the key in the record. Storage is not trusted on its own.
                guard EntityGenesisService.isGenesisLink(record.linkID) else { return true }
                guard let seal else { return false }
                return (try? EntityGenesisService.verify(seal: seal, record: record)) != nil
            }
        await IdentityLinkRegistry.shared.restore(owner: ownerKey, records: records, genesisSeal: seal)
    }

    private var linkRegistryOwner: IdentityPublicKeyDescriptor? {
        try? IdentityLinkProtocolService.descriptor(for: storedOwnerIdentity)
    }

    /// The owner key everything this anchor writes to the registry is filed
    /// under. An owner that shows no signing key has no links.
    private func requireLinkRegistryOwner() throws -> IdentityPublicKeyDescriptor {
        guard let ownerKey = linkRegistryOwner else {
            throw IdentityLinkCompletionError.missingRequiredContext("ownerIdentity")
        }
        return ownerKey
    }
    
    public override func encode(to encoder: Encoder) throws {
      var container = encoder.container(keyedBy: CodingKeys.self)
      try container.encode(storage, forKey: .storage)
      try super.encode(to: encoder)
    }

    private func readSideFile(filename: String) async throws -> Data {
        let stored = try await getFileDataInCellDirectory(filename: filename)
        let plaintext = try EntityAnchorPersistence.decode(stored, cellUUID: uuid, filename: filename)
        if !CellPersistenceCrypto.isEncryptedEnvelope(stored),
           EntityAnchorPersistence.requiresEncryption(agreement: agreementTemplate) {
            legacySideFiles.insert(filename)
        }
        return plaintext
    }

    private func writeSideFile(_ plaintext: Data, filename: String) async throws {
        let stored = try EntityAnchorPersistence.encode(plaintext, cellUUID: uuid, filename: filename,
            owner: storedOwnerIdentity, agreement: agreementTemplate)
        try await writeFileDataInCellDirectory(fileData: stored, filename: filename)
        legacySideFiles.remove(filename)
    }

    func loadKeypathStorage() async throws -> Entity {
        let entityJsonData = try await readSideFile(filename: EntityAnchorCell.storageFilename)
        let loadedEntity = try JSONDecoder().decode(Entity.self, from: entityJsonData)
        return loadedEntity
    }

    private func loadAuthorityJournalIfPresent() async throws -> EntityAuthorityJournalDocument {
        do {
            let data = try await readSideFile(filename: EntityAnchorCell.authorityJournalFilename)
            return try JSONDecoder().decode(EntityAuthorityJournalDocument.self, from: data)
        } catch {
            if Self.isMissingFile(error) {
                return EntityAuthorityJournalDocument()
            }
            throw error
        }
    }

    func saveKeypathStorage(entity: Entity) async throws {
        await authorityCommitGate.acquire()
        do {
            try ensurePersistenceAvailable()
            let recovered = try authorityJournal.replay(on: entity)
            guard try Self.canonicalEntityData(recovered) == Self.canonicalEntityData(entity) else {
                self.storage = recovered
                throw EntityAuthorityCommitError.journalCorrupt("legacy_write_conflicts_with_committed_keypath")
            }
            try await writeKeypathStorage(entity: entity)
            self.storage = entity
            await authorityCommitGate.release()
        } catch {
            await authorityCommitGate.release()
            throw error
        }
    }

    private func writeKeypathStorage(entity: Entity) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let entityData = try encoder.encode(entity)
        try await writeSideFile(entityData, filename: EntityAnchorCell.storageFilename)
    }

    private func writeAuthorityJournal(_ journal: EntityAuthorityJournalDocument) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(journal)
        try await writeSideFile(data, filename: EntityAnchorCell.authorityJournalFilename)
    }

    func set(keypath: String, value: ValueType) async throws {
        try await set(keypath: keypath, value: value, tracedFor: nil)
    }

    /// Direct write. With a proven owner, the change and its trace land in
    /// the same snapshot (purpose://candidate.entitetsdata.change-leaves-a-trace).
    func set(keypath: String, value: ValueType, tracedFor signer: Identity?) async throws {
        // Validate
        // Check if it is a change
        try EntityValidatedContactRecordV1.rejectDirectMutation(to: keypath)
        try EntityRelationRecordV1.rejectDirectMutation(to: keypath, value: value)
        try EntityAnchorLinkGuard.rejectEntityDataMutation(to: keypath)

        // write to storage
        var updated = self.storage
        try updated.set(keypath: keypath, setValue: value)
        if let signer {
            try EntityChangeTrace.append(EntityChangeTrace.entry(keypath: keypath, signedBy: signer), to: &updated)
        }
        try await saveKeypathStorage(entity: updated)
        
        // Check whether we should post a storage saved notification? (Flow Element)
        
        
    }

    /// Scanner's two proofs and relation commit together after owner authorization.
    /// Context is process-local and only narrows authority. Never accepts a
    /// channel/payload identity in place of the local owner's proof.
    func persistScannerEncounter(_ encounter: Object, requester: Identity,
                                 context: ScannerConsumerContext,
                                 beforeCommit: ((String) async -> Void)? = nil) async throws {
        try await ensureRuntimeReady()
        try context.check()
        guard await requesterProvesOwnership(requester) else { throw KeypathStorageErrors.denied }
        try context.check()
        guard await validateAccess("-w--", at: "proofs", for: requester) else { throw KeypathStorageErrors.denied }
        try context.check()
        guard await validateAccess("-w--", at: "relations", for: requester) else { throw KeypathStorageErrors.denied }
        try context.check()
        await authorityCommitGate.acquire()
        do {
            try context.check()
            try ensurePersistenceAvailable()
            guard case let .string(id)? = encounter["encounterId"], UUID(uuidString: id)?.uuidString == id,
                  case let .identity(remote)? = encounter["remoteIdentity"],
                  !remote.uuid.isEmpty, remote.uuid.utf8.count <= 128,
                  remote.uuid.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }) else { throw SetValueError.paramErr }
            let encounterPath = "proofs.encounters.\(id)"
            let relationPath = "relations.identities.\(remote.uuid)"
            for path in [encounterPath, relationPath] {
                guard await validateAccess("-w--", at: path, for: requester) else { throw KeypathStorageErrors.denied }
                try context.check()
            }
            var updated = storage
            guard (try? updated.get(keypath: encounterPath)) == nil else { throw SetValueError.paramErr }
            try updated.set(keypath: encounterPath, setValue: .object(encounter))
            try updated.set(keypath: relationPath, setValue: .identity(remote))
            try EntityChangeTrace.append(EntityChangeTrace.entry(keypath: encounterPath, signedBy: requester), to: &updated)
            let recovered = try authorityJournal.replay(on: updated)
            guard try Self.canonicalEntityData(recovered) == Self.canonicalEntityData(updated) else {
                throw EntityAuthorityCommitError.journalCorrupt("scanner_write_conflicts_with_committed_keypath")
            }
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let bytes = try EntityAnchorPersistence.encode(encoder.encode(updated), cellUUID: uuid,
                filename: Self.storageFilename, owner: storedOwnerIdentity, agreement: agreementTemplate)
            await beforeCommit?("storage")
            try Task.checkCancellation()
            // No await from final session check through atomic file replacement
            // and in-memory installation. Close/revoke and this effect have one
            // linearization point. A commit which won before close is durable.
            try context.perform {
                let file = try CellStoragePathPolicy.filename(Self.storageFilename, under: getCellDirectory())
                try bytes.write(to: file, options: [.atomic])
                storage = updated
                legacySideFiles.remove(Self.storageFilename)
            }
            await authorityCommitGate.release()
        } catch {
            await authorityCommitGate.release()
            throw error
        }
    }

    private func persistBatchEnvelope(
        _ envelope: EntityBatchPersistEnvelope,
        requester: Identity
    ) async throws -> EntityAnchorBatchPersistResult {
        // Genesis on first need. Outside the gate: sealing writes through
        // saveKeypathStorage, which takes the gate itself. Only a proven owner
        // seals; anyone else falls through to the ownership guard below.
        if loadGenesisSeal() == nil, await requesterProvesOwnership(requester) {
            _ = try await performGenesis(requester: requester, trigger: .firstPersist, ownershipAlreadyProven: true)
        }
        await authorityCommitGate.acquire()
        do {
            try ensurePersistenceAvailable()
            let verificationAuthority = storedOwnerIdentity
            guard try authorityJournal.verifyReceipts(authority: verificationAuthority) else {
                throw EntityAuthorityCommitError.journalCorrupt("authority_receipt_signature")
            }
            guard await requesterProvesOwnership(requester) else {
                throw EntityAuthorityCommitError.requesterMismatch
            }
            // purpose://prompt.unknown fails closed (lesson.purpose-never-grants-rights).
            try EntityChangeTrace.requireKnownPurpose(envelope)
            try EntityValidatedContactRecordV1.validatePersistenceEnvelope(envelope)
            let relationPolicy = EntityRelationRecordV1.interactionPolicy(
                from: try? storage.get(keypath: EntityRelationRecordV1.interactionPolicyKeypath)
            )
            try EntityRelationRecordV1.validatePersistenceEnvelope(envelope, interactionPolicy: relationPolicy)
            // A batch carries entity data. Links have their own ceremony.
            try EntityAnchorLinkGuard.rejectEntityDataMutations(to: envelope.mutations.map(\.keypath))
            var relationEvents: [String: ValueType] = [:]
            for mutation in envelope.mutations where EntityRelationRecordV1.isRelationChronicleKeypath(mutation.keypath) {
                let stored: ValueType?
                if let pending = relationEvents[mutation.keypath] {
                    stored = pending
                } else {
                    stored = try? storage.get(keypath: mutation.keypath)
                }
                try EntityRelationRecordV1.validateExistingEvent(stored, proposed: mutation.value)
                relationEvents[mutation.keypath] = mutation.value
            }
            // The stored descriptor is intentionally public-only. After an explicit
            // ownership proof, the active requester supplies the vault-backed signer.
            let authority = requester
            let recoveredStorage = try authorityJournal.replay(on: self.storage)
            let result: EntityAnchorBatchPersistResult
            if envelope.commitRequest == nil {
                var updatedStorage = recoveredStorage
                for mutation in envelope.mutations {
                    try updatedStorage.set(keypath: mutation.keypath, setValue: mutation.value)
                }
                // One batch, one trace entry — in the same snapshot as the change.
                try EntityChangeTrace.append(
                    EntityChangeTrace.entry(for: envelope, signedBy: requester, receipt: nil),
                    to: &updatedStorage
                )
                try await writeKeypathStorage(entity: updatedStorage)
                self.storage = updatedStorage
                result = EntityAnchorBatchPersistResult(
                    persistedPaths: envelope.mutations.map(\.keypath),
                    receipt: nil,
                    idempotentReplay: false
                )
            } else {
                let outcome = try await authorityJournal.appending(
                    envelope: envelope,
                    to: recoveredStorage,
                    requester: requester,
                    authority: authority,
                    authorityCellUUID: uuid,
                    committedAtEpochMilliseconds: Int(Date().timeIntervalSince1970 * 1_000)
                )
                try await writeAuthorityJournal(outcome.journal)
                var tracedSnapshot = outcome.snapshot
                if outcome.idempotentReplay == false {
                    // One batch, one trace entry. A replayed batch is the same change,
                    // so it gets no second entry.
                    try EntityChangeTrace.append(
                        EntityChangeTrace.entry(for: envelope, signedBy: requester, receipt: outcome.receipt),
                        to: &tracedSnapshot
                    )
                }
                self.authorityJournal = outcome.journal
                self.storage = tracedSnapshot
                try await writeKeypathStorage(entity: tracedSnapshot)
                result = EntityAnchorBatchPersistResult(
                    persistedPaths: envelope.mutations.map(\.keypath),
                    receipt: outcome.receipt,
                    idempotentReplay: outcome.idempotentReplay
                )
            }
            await authorityCommitGate.release()
            return result
        } catch {
            await authorityCommitGate.release()
            throw error
        }
    }
    
    func get(keypath: String) async throws -> ValueType? {
        try self.storage.get(keypath: keypath)
    }
    
    func reloadStorage() async throws {
        await authorityCommitGate.acquire()
        do {
            try ensurePersistenceAvailable()
            let loadedStorage = try await self.loadKeypathStorage()
            let loadedJournal = try await self.loadAuthorityJournalIfPresent()
            try loadedJournal.validateStructure()
            guard try loadedJournal.verifyReceipts(authority: storedOwnerIdentity) else {
                throw EntityAuthorityCommitError.journalCorrupt("authority_receipt_signature")
            }
            self.authorityJournal = loadedJournal
            self.storage = try loadedJournal.replay(on: loadedStorage)
            await authorityCommitGate.release()
        } catch {
            await authorityCommitGate.release()
            throw error
        }
        let setDataObject: Object = ["reload" : .string("reload_persistant_data"), "timestamp" : .float(Date.now.timeIntervalSince1970)]
        var flowElement = FlowElement(title: "Reload", content: .object(setDataObject), properties: FlowElement.Properties(type: .event, contentType: .object))
        flowElement.origin = self.uuid
        
        if let vault = CellBase.defaultIdentityVault,
           let requester = await vault.identity(for: "private", makeNewIfNotFound: true ) {
            self.pushFlowElement(flowElement, requester: requester)
        }
        
    }

    private func identityLinksValue(for keypath: String) throws -> ValueType {
        if keypath == "identityLinks" || keypath == "identityLinks.state" || keypath == "state" {
            let records = (try? storage.get(keypath: "identityLinks.records")) ?? .object(Object())
            let used = (try? storage.get(keypath: "identityLinks.usedApprovalJTIs")) ?? .object(Object())
            let genesis = (try? storage.get(keypath: EntityGenesisService.sealKeypath)) ?? .null
            return .object([
                "status": .string("ready"),
                "sealed": .bool(loadGenesisSeal() != nil),
                "genesis": genesis,
                "records": records,
                "usedApprovalJTIs": used,
                "summary": .string("EntityAnchor identityLinks er klar for approveEnrollment, completeEnrollment og revoke.")
            ])
        }
        return try storage.get(keypath: keypath)
    }

    private func handleIdentityLinksSet(keypath: String, value: ValueType, requester: Identity) async -> ValueType? {
        do {
            switch keypath {
            case "identityLinks.genesis":
                return try await sealGenesis(value: value, requester: requester)
            case "identityLinks.approveEnrollment":
                return try await approveIdentityEnrollment(value: value, requester: requester)
            case "identityLinks.completeEnrollment":
                return try await completeIdentityEnrollment(value: value, requester: requester)
            case "identityLinks.admissionChallenge":
                return try await issueLinkAdmissionChallenge(requester: requester)
            case "identityLinks.admit":
                return try await admitIdentityLink(value: value, requester: requester)
            case "identityLinks.designateStatusAuthority":
                return try await designateLinkStatusAuthority(requester: requester)
            case "identityLinks.statusList":
                return try await issueLinkStatusList()
            case "identityLinks.acceptStatus":
                return try await acceptLinkStatus(value: value)
            case "identityLinks.revoke":
                return try await revokeIdentityLink(value: value, requester: requester)
            default:
                if EntityGenesisService.isImmutableGenesisKeypath(keypath) {
                    throw EntityGenesisError.genesisKeypathIsImmutable(keypath)
                }
                if keypath.hasPrefix(EntityGenesisService.recordsKeypath + "."),
                   let seal = loadGenesisSeal(),
                   keypath == EntityGenesisService.recordKeypath(linkID: seal.linkID) {
                    throw EntityGenesisError.genesisKeypathIsImmutable(keypath)
                }
                let provesOwnership = await requesterProvesOwnership(requester)
                let freshAuthenticationRequired = await IdentityLinkRuntimePolicy.shared.requireFreshAuthEvidence
                try EntityAnchorLinkGuard.rejectRawLinkWrite(
                    to: keypath,
                    requesterProvesOwnership: provesOwnership,
                    freshAuthenticationRequired: freshAuthenticationRequired
                )
                try storage.set(keypath: keypath, setValue: value)
                try await saveKeypathStorage(entity: storage)
                await restoreIdentityLinkRegistry()
                pushIdentityLinkEvent(keypath: keypath, value: value, requester: requester)
                return .object(["status": .string("stored"), "keypath": .string(keypath)])
            }
        } catch {
            return .object([
                "status": .string("error"),
                "keypath": .string(keypath),
                "message": .string(String(describing: error))
            ])
        }
    }

    private func approveIdentityEnrollment(value: ValueType, requester: Identity) async throws -> ValueType {
        let envelope = try decodeValue(value, as: IdentityLinkApprovalEnvelope.self)
        try await EntityAnchorLinkGuard.requireApprover(
            requester, owner: storedOwnerIdentity, identityDomain: identityDomain)
        let package = try await IdentityLinkProtocolService.approveEnrollment(
            envelope,
            issuerIdentity: requester
        )
        let packageValue = try IdentityLinkProtocolService.value(from: package)
        let approvalKey = safeIdentityLinkKey(package.approval.approvalID)
        let keypath = "identityLinks.approvals.\(approvalKey)"
        try storage.set(keypath: keypath, setValue: packageValue)
        try await saveKeypathStorage(entity: storage)
        pushIdentityLinkEvent(keypath: keypath, value: packageValue, requester: requester)
        return .object([
            "status": .string("approved"),
            "approvalID": .string(package.approval.approvalID),
            "approvalPackage": packageValue
        ])
    }

    private func completeIdentityEnrollment(value: ValueType, requester: Identity) async throws -> ValueType {
        var envelope = try decodeValue(value, as: IdentityLinkCompletionEnvelope.self)
        // The approval and the credential are signed by `issuerIdentity`. Unless
        // that key already is this entity, anyone could approve their own link.
        let policyRequiresEvidence = await IdentityLinkRuntimePolicy.shared.requireFreshAuthEvidence
        let provesOwnership = await requesterProvesOwnership(requester)
        try await EntityAnchorLinkGuard.requireIssuer(
            envelope.issuerIdentity, owner: storedOwnerIdentity, identityDomain: identityDomain,
            requesterProvesOwnership: provesOwnership, freshAuthenticationRequired: policyRequiresEvidence)
        let policyVerifier = await IdentityLinkRuntimePolicy.shared.freshAuthVerifier
        if policyRequiresEvidence {
            envelope.requireFreshAuthEvidence = true
        }
        // The host says who it is. What the envelope claims the host expects is not read.
        if let hostAudience = await IdentityLinkRuntimePolicy.shared.hostAudience {
            envelope.expectedAudience = hostAudience
        }
        if let hostOrigin = await IdentityLinkRuntimePolicy.shared.hostOrigin {
            envelope.expectedOrigin = hostOrigin
        }
        let result = try await IdentityLinkProtocolService.verifyCompletion(
            envelope,
            usedApprovalJTIs: usedApprovalJTIs(),
            freshAuthVerifier: policyVerifier
        )
        let recordValue = try IdentityLinkProtocolService.value(from: result.record)
        let recordKey = safeIdentityLinkKey(result.record.linkID)
        let jtiKey = safeIdentityLinkKey(result.approvalJTI)
        let recordKeypath = "identityLinks.records.\(recordKey)"
        let proofKeypath = "proofs.identityLinks.\(recordKey)"
        let replayKeypath = "identityLinks.usedApprovalJTIs.\(jtiKey)"
        let proofValue: ValueType = .object([
            "record": recordValue,
            "requestHash": .data(result.requestHash),
            "approvalJTI": .string(result.approvalJTI),
            "credentialID": .string(result.credentialID),
            "presentationID": .string(result.presentationID),
            "completedAt": .string(result.record.linkedAt)
        ])

        try storage.set(keypath: recordKeypath, setValue: recordValue)
        try storage.set(keypath: proofKeypath, setValue: proofValue)
        try storage.set(keypath: replayKeypath, setValue: .string(result.approvalJTI))
        try await saveKeypathStorage(entity: storage)
        await IdentityLinkRegistry.shared.register(owner: try requireLinkRegistryOwner(), completion: result)
        pushIdentityLinkEvent(keypath: recordKeypath, value: recordValue, requester: requester)

        return .object([
            "status": .string("completed"),
            "record": recordValue,
            "recordKeypath": .string(recordKeypath),
            "proofKeypath": .string(proofKeypath),
            "approvalJTI": .string(result.approvalJTI)
        ])
    }

    // purpose://candidate.entitetsutvidelse.credential-admits
    // A key linked into this entity on another host shows the credential it
    // was issued there. All rules are in EntityLinkAdmission.
    //
    // Kjetil 2026-11-30: these two entries, and only these, are open to any
    // key. A key this host has never seen has no agreement to come in on, and
    // what it hands in proves itself: a credential signed by the entity, a
    // presentation signed by the key over this host's own challenge, and a
    // status list signed by the authority the owner key pointed out. Nothing
    // is read or changed for a caller whose proof does not hold.
    public static let openLinkAdmissionEntries: Set<String> = [
        "identityLinks.admissionChallenge", "identityLinks.admit"
    ]

    public override func validateCellSpecificAccess(_ requestedAccess: String, at keypath: String, for identity: Identity) async -> Bool {
        requestedAccess == "-w--" && Self.openLinkAdmissionEntries.contains(keypath)
    }

    private func issueLinkAdmissionChallenge(requester: Identity) async throws -> ValueType {
        let hostAudience = await IdentityLinkRuntimePolicy.shared.hostAudience
        let asking = requester.uuid + ":" + (requester.publicSecureKey?.compressedKey?.base64EncodedString() ?? "")
        let challenge = try await EntityLinkAdmissionChallenges.shared.issue(domain: hostAudience ?? identityDomain, requester: asking)
        return .object([
            "status": .string("challenge"),
            "admissionChallenge": try IdentityLinkProtocolService.value(from: challenge)
        ])
    }

    private func admitIdentityLink(value: ValueType, requester: Identity) async throws -> ValueType {
        let envelope = try decodeValue(value, as: EntityLinkAdmissionEnvelope.self)
        // The list the key carries from the entity's home is taken first: the
        // issuer of the credential may itself be a key admitted here. The list
        // proves itself against the owner key this host knows, whoever hands it in.
        if let status = envelope.status {
            try await IdentityLinkRegistry.shared.acceptStatus(owner: try requireLinkRegistryOwner(), envelope: status)
        }
        let result = try await EntityLinkAdmission.verify(
            envelope: envelope, owner: storedOwnerIdentity, identityDomain: identityDomain)
        let recordKey = safeIdentityLinkKey(result.record.linkID)
        let recordKeypath = "identityLinks.records.\(recordKey)"
        // Showing the credential again never brings back a link revoked here.
        if let existingValue = try? storage.get(keypath: recordKeypath),
           let existing = try? decodeValue(existingValue, as: IdentityLinkRecord.self),
           existing.status != .active {
            throw IdentityLinkCompletionError.replayDetected(result.record.linkID)
        }
        let recordValue = try IdentityLinkProtocolService.value(from: result.record)
        let proofKeypath = "proofs.identityLinks.\(recordKey)"
        try storage.set(keypath: recordKeypath, setValue: recordValue)
        try storage.set(keypath: proofKeypath, setValue: .object([
            "record": recordValue,
            "credentialID": .string(result.credentialID),
            "presentationID": .string(result.presentationID),
            "admittedAt": .string(result.record.linkedAt)
        ]))
        try await saveKeypathStorage(entity: storage)
        await IdentityLinkRegistry.shared.admit(owner: try requireLinkRegistryOwner(), record: result.record)
        pushIdentityLinkEvent(keypath: recordKeypath, value: recordValue, requester: requester)
        return .object([
            "status": .string("admitted"),
            "record": recordValue,
            "recordKeypath": .string(recordKeypath)
        ])
    }

    // purpose://candidate.entitetsutvidelse.status-list
    // All rules are in EntityLinkStatus and IdentityLinkRegistry.
    private static let linkStatusAuthorityContext = "entity-link-status"
    private static let linkStatusAuthorityKeypath = "identityLinks.statusAuthority"

    private func linkStatusAuthorityIdentity() async throws -> Identity {
        guard let authority = await CellBase.defaultIdentityVault?.identity(
            for: Self.linkStatusAuthorityContext, makeNewIfNotFound: true) else {
            throw EntityLinkStatusError.signingFailed
        }
        return authority
    }

    private func designateLinkStatusAuthority(requester: Identity) async throws -> ValueType {
        // Only the owner key itself points out who vouches for the entity's links.
        let provesOwnership = await requesterProvesOwnership(requester)
        guard requester.uuid == storedOwnerIdentity.uuid, provesOwnership else {
            throw EntityLinkStatusError.designationNotSignedByOwner
        }
        let authority = try await linkStatusAuthorityIdentity()
        let designation = try await EntityLinkStatus.designate(
            authority: try IdentityLinkProtocolService.descriptor(for: authority), owner: requester)
        let value = try IdentityLinkProtocolService.value(from: designation)
        try storage.set(keypath: Self.linkStatusAuthorityKeypath, setValue: value)
        try await saveKeypathStorage(entity: storage)
        return .object(["status": .string("designated"), "statusAuthority": value])
    }

    private func issueLinkStatusList() async throws -> ValueType {
        guard let stored = try? storage.get(keypath: Self.linkStatusAuthorityKeypath),
              let designation = try? decodeValue(stored, as: EntityLinkStatusAuthority.self) else {
            throw EntityLinkStatusError.designationNotSignedByOwner
        }
        let authority = try await linkStatusAuthorityIdentity()
        guard authority.uuid == designation.authority.uuid,
              authority.publicSecureKey?.compressedKey == designation.authority.publicKey else {
            throw EntityLinkStatusError.listNotSignedByAuthority
        }
        var valid: [String] = []
        if case let .object(records)? = try? storage.get(keypath: "identityLinks.records") {
            let now = Date()
            for (key, recordValue) in records {
                guard let record = try? decodeValue(recordValue, as: IdentityLinkRecord.self),
                      record.status == .active, record.isCurrent(at: now),
                      EntityGenesisService.isGenesisLink(record.linkID) == false else { continue }
                if let admitted = EntityLinkAdmission.credentialID(forAdmittedLinkID: record.linkID) {
                    // A link this host itself only knows from another host is passed on while it holds.
                    let standing = await IdentityLinkRegistry.shared.standing(of: record, owner: try requireLinkRegistryOwner())
                    if standing.usable { valid.append(admitted) }
                } else if case let .string(credentialID)? = try? storage.get(keypath: "proofs.identityLinks.\(key).credentialID") {
                    valid.append(credentialID)
                }
            }
        }
        let envelope = EntityLinkStatusEnvelope(
            designation: designation,
            list: try await EntityLinkStatus.issue(
                ownerUUID: storedOwnerIdentity.uuid, validCredentialIDs: valid, authority: authority))
        return .object(["status": .string("statusList"), "linkStatus": try IdentityLinkProtocolService.value(from: envelope)])
    }

    private func acceptLinkStatus(value: ValueType) async throws -> ValueType {
        let envelope = try decodeValue(value, as: EntityLinkStatusEnvelope.self)
        try await IdentityLinkRegistry.shared.acceptStatus(owner: try requireLinkRegistryOwner(), envelope: envelope)
        return .object(["status": .string("accepted"), "issuedAt": .string(envelope.list.issuedAt)])
    }

    private func revokeIdentityLink(value: ValueType, requester: Identity) async throws -> ValueType {
        let linkID: String
        if case let .string(rawLinkID) = value {
            linkID = rawLinkID
        } else {
            let object = try decodeValue(value, as: Object.self)
            guard case let .string(rawLinkID)? = object["linkID"] else {
                throw IdentityLinkCompletionError.missingRequiredContext("linkID")
            }
            linkID = rawLinkID
        }

        if EntityGenesisService.isGenesisLink(linkID) {
            throw EntityGenesisError.cannotRevokeGenesisLink(linkID)
        }
        let recordKey = safeIdentityLinkKey(linkID)
        let recordKeypath = "identityLinks.records.\(recordKey)"
        let recordValue = try storage.get(keypath: recordKeypath)
        let record = try decodeValue(recordValue, as: IdentityLinkRecord.self)
        let revoked = IdentityLinkRecord(
            linkID: record.linkID,
            entityBinding: record.entityBinding,
            linkedIdentity: record.linkedIdentity,
            approvedDomains: record.approvedDomains,
            approvedIdentityContexts: record.approvedIdentityContexts,
            approvedScopes: record.approvedScopes,
            issuerIdentityUUID: record.issuerIdentityUUID,
            issuerType: record.issuerType,
            status: .revoked,
            linkedAt: record.linkedAt,
            lastUsedAt: record.lastUsedAt,
            revokedAt: IdentityLinkProtocolService.iso8601(Date()),
            revocationReference: record.revocationReference,
            validUntil: record.validUntil
        )
        let revokedValue = try IdentityLinkProtocolService.value(from: revoked)
        try storage.set(keypath: recordKeypath, setValue: revokedValue)
        try storage.set(keypath: "proofs.identityLinks.\(recordKey).record", setValue: revokedValue)
        try await saveKeypathStorage(entity: storage)
        await IdentityLinkRegistry.shared.revoke(owner: try requireLinkRegistryOwner(), linkID: record.linkID, revokedAt: revoked.revokedAt ?? "")
        pushIdentityLinkEvent(keypath: recordKeypath, value: revokedValue, requester: requester)
        return .object([
            "status": .string("revoked"),
            "record": revokedValue,
            "recordKeypath": .string(recordKeypath)
        ])
    }


    // MARK: - Genesis
    // purpose://candidate.entitetsdata.genesis-seals-to-initiator
    //
    // The first time this anchor must persist entity data it is sealed to the
    // identity that did it. The seal is a signed IdentityLinkRecord issued by
    // the initiator to itself, with scope same_entity, so the initiator is
    // recognised through the same IdentityLinkRegistry path as any other linked
    // identity. Nothing below ever removes it.

    private func sealGenesis(value: ValueType, requester: Identity) async throws -> ValueType {
        var trigger: EntityGenesisTrigger = .firstPersist
        if case let .object(object) = value,
           case let .string(raw)? = object["trigger"],
           let parsed = EntityGenesisTrigger(rawValue: raw) {
            trigger = parsed
        } else if case let .string(raw) = value, let parsed = EntityGenesisTrigger(rawValue: raw) {
            trigger = parsed
        }
        let result = try await performGenesis(requester: requester, trigger: trigger, ownershipAlreadyProven: false)
        return .object([
            "status": .string("sealed"),
            "seal": try IdentityLinkProtocolService.value(from: result.seal),
            "record": try IdentityLinkProtocolService.value(from: result.record)
        ])
    }

    /// Must be called OUTSIDE `authorityCommitGate`: it writes through
    /// `saveKeypathStorage`, which takes that gate itself.
    private func performGenesis(
        requester: Identity,
        trigger: EntityGenesisTrigger,
        ownershipAlreadyProven: Bool
    ) async throws -> EntityGenesisResult {
        if let existing = loadGenesisSeal() {
            throw EntityGenesisError.alreadySealed(linkID: existing.linkID)
        }
        if ownershipAlreadyProven == false {
            guard await requesterProvesOwnership(requester) else {
                throw EntityGenesisError.initiatorIsNotOwner(requester: requester.uuid, owner: storedOwnerIdentity.uuid)
            }
        }
        let result = try await EntityGenesisService.seal(
            anchorID: uuid,
            initiator: requester,
            identityDomain: identityDomain,
            trigger: trigger
        )
        let sealValue = try IdentityLinkProtocolService.value(from: result.seal)
        let recordValue = try IdentityLinkProtocolService.value(from: result.record)
        let recordKey = EntityGenesisService.safeRecordKey(result.record.linkID)
        try storage.set(keypath: EntityGenesisService.sealKeypath, setValue: sealValue)
        try storage.set(keypath: EntityGenesisService.recordKeypath(linkID: result.record.linkID), setValue: recordValue)
        try storage.set(keypath: "proofs.identityLinks.\(recordKey)", setValue: .object([
            "record": recordValue,
            "seal": sealValue
        ]))
        try await saveKeypathStorage(entity: storage)
        await restoreIdentityLinkRegistry()
        pushIdentityLinkEvent(keypath: EntityGenesisService.sealKeypath, value: sealValue, requester: requester)
        return result
    }

    private func loadGenesisSeal() -> EntityGenesisSeal? {
        guard let value = try? storage.get(keypath: EntityGenesisService.sealKeypath) else {
            return nil
        }
        return try? decodeValue(value, as: EntityGenesisSeal.self)
    }

    private func usedApprovalJTIs() -> Set<String> {
        guard let usedValue = try? storage.get(keypath: "identityLinks.usedApprovalJTIs"),
              case let .object(usedObject) = usedValue else {
            return []
        }
        return Set(usedObject.compactMap { key, value in
            if case let .string(jti) = value {
                return jti
            }
            return key
        })
    }

    private func decodeValue<T: Decodable>(_ value: ValueType, as type: T.Type) throws -> T {
        let data = try JSONEncoder().encode(value)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func safeIdentityLinkKey(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        return String(value.unicodeScalars.map { allowed.contains($0) ? Character($0) : "_" })
    }

    // MARK: - Flow placement (Docs/FlowPlacement.md)

    private func installFlowPlacementKeys(owner: Identity) async {
        await addInterceptForGet(requester: owner, key: FlowPlacementLedger.state, getValueIntercept: { [weak self] _, requester in
            guard let self else { return .null }
            guard await self.validateAccess("r---", at: "flowPlacement", for: requester) else {
                return .string("denied")
            }
            do {
                let book = try FlowPlacementLedger.load(try? self.storage.get(keypath: FlowPlacementLedger.bookKeypath))
                return try FlowPlacementLedger.stateValue(book, now: Date())
            } catch {
                return .object(["status": .string("error"), "message": .string(String(describing: error))])
            }
        })
        for action in FlowPlacementLedger.setActions {
            await addInterceptForSet(requester: owner, key: action, setValueIntercept: { [weak self] keypath, value, requester in
                guard let self else { return nil }
                return await self.handleFlowPlacementSet(action: action, value: value, requester: requester)
            })
        }
    }

    /// Only the owner or a verified same-entity linked identity may change
    /// placement. The template has no flowPlacement grant, so no contract opens it.
    private func handleFlowPlacementSet(action: String, value: ValueType, requester: Identity) async -> ValueType? {
        guard await validateAccess("-w--", at: "flowPlacement", for: requester) else {
            return .object(["status": .string("denied"), "keypath": .string(action)])
        }
        return await flowPlacementGate.withExclusiveAccess {
            do {
                let current = try FlowPlacementLedger.load(try? self.storage.get(keypath: FlowPlacementLedger.bookKeypath))
                let (book, response) = try FlowPlacementLedger.apply(action: action, value: value, to: current, now: Date())
                var updated = self.storage
                try updated.set(keypath: FlowPlacementLedger.bookKeypath, setValue: try FlowPlacementLedger.encode(book))
                try await self.saveKeypathStorage(entity: updated)
                if case let .object(object) = response, let decisions = object["decisions"] {
                    var flowElement = FlowElement(title: "Flow placement", content: .object(["action": .string(action), "decisions": decisions]), properties: FlowElement.Properties(type: .event, contentType: .object))
                    flowElement.origin = self.uuid
                    flowElement.topic = FlowPlacementLedger.flowTopic
                    self.pushFlowElement(flowElement, requester: requester)
                }
                return response
            } catch {
                return .object(["status": .string("error"), "keypath": .string(action), "message": .string(String(describing: error))])
            }
        }
    }

    private func pushIdentityLinkEvent(keypath: String, value: ValueType, requester: Identity) {
        let payloadObject: Object = [
            "keypath": .string(keypath),
            "data": value,
            "status": .string("persisted")
        ]
        var flowElement = FlowElement(title: "Identity link update", content: .object(payloadObject), properties: FlowElement.Properties(type: .content, contentType: .object))
        flowElement.origin = self.uuid
        flowElement.topic = "entity.identityLinks"
        self.pushFlowElement(flowElement, requester: requester)
    }

    private func authorityCommitStateValue() async throws -> ValueType {
        await authorityCommitGate.acquire()
        do {
            try ensurePersistenceAvailable()
            let value = try authorityJournal.state().valueType()
            await authorityCommitGate.release()
            return value
        } catch {
            await authorityCommitGate.release()
            throw error
        }
    }

    private func ensurePersistenceAvailable() throws {
        if let persistenceFailureReason {
            throw EntityAuthorityCommitError.journalCorrupt(persistenceFailureReason)
        }
    }

    private func authorityCommitFailurePayload(_ error: Error) -> Object {
        guard let commitError = error as? EntityAuthorityCommitError else {
            return [
                "status": .string("failed"),
                "error": .string(String(describing: error))
            ]
        }
        return [
            "status": .string(commitError.isConflict ? "conflict" : "failed"),
            "errorCode": .string(commitError.code),
            "error": .string(commitError.localizedDescription),
            "commitState": (try? authorityJournal.state().valueType()) ?? .null
        ]
    }

    private static func isMissingFile(_ error: Error) -> Bool {
        let nsError = error as NSError
        return nsError.domain == NSCocoaErrorDomain
            && nsError.code == CocoaError.fileReadNoSuchFile.rawValue
    }

    private static func canonicalEntityData(_ entity: Entity) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(entity)
    }

    func deletePrefix(_ prefix: String, from string: String) -> String {
        guard string.hasPrefix(prefix) else { return string }
        return String(string.dropFirst(prefix.count))
    }
    
}

private struct EntityAnchorBatchPersistResult {
    var persistedPaths: [String]
    var receipt: EntityAuthorityCommitReceipt?
    var idempotentReplay: Bool
}

private actor EntityAuthorityCommitGate {
    private var locked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if locked == false {
            locked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func release() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}
