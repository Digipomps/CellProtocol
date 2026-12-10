// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors
import Foundation

/// Private semantic sources shared by native and server hosts. Hosts must set
/// CellBase.documentRootPath before accessing them. No raw location/person data.
open class ContextProducerCell: GeneralCell {
    open class var producerKind: ContextProducerKind { .place }
    private let producerQueue = DispatchQueue(label: "ContextProducerCell.state")
    private var producerState: ContextProducerState?
    private var minimumPersistedRevision = 0
    private enum ProducerCodingKeys: String, CodingKey { case contextProducerRevision }
    private var producerEmitter: ((FlowElement) -> Void)?
    private var boundaryTask: Task<Void, Never>?
    private var wakeGeneration = UUID()

    public required init(owner: Identity) async { await super.init(owner: owner) }
    public required init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: ProducerCodingKeys.self)
        minimumPersistedRevision = try container.decodeIfPresent(Int.self, forKey: .contextProducerRevision) ?? 0
        guard minimumPersistedRevision >= 0 else { throw ContextProducerError.invalidState }
        try super.init(from: decoder)
    }
    public override func encode(to encoder: Encoder) throws {
        try super.encode(to: encoder)
        var container = encoder.container(keyedBy: ProducerCodingKeys.self)
        try container.encode(producerQueue.sync { minimumPersistedRevision }, forKey: .contextProducerRevision)
    }
    deinit { boundaryTask?.cancel() }

    public override func installCellRuntimeBindingsForAccess() async throws {
        let owner = storedOwnerIdentity
        let emitter = await makeCellOwnedFlowEmitterForRuntimeBinding(requester: owner)
        try producerQueue.sync {
            producerEmitter = emitter
            try loadLocked()
            try refreshLocked()
        }
        await registerGet(key: "context", owner: owner, returns: ContextProducerSchemas.snapshot(), permissions: ["r---"],
            description: .string("Private semantic observation and producer configuration; expired observation means unknown.")) { [weak self] requester in
            guard let self else { return .null }
            guard await self.requesterProvesOwnership(requester) else { return .string("denied") }
            do {
                return try self.producerQueue.sync {
                    try self.refreshLocked()
                    guard let state = self.producerState else { throw ContextProducerError.invalidState }
                    return .object(["observation": try ContextCodec.encode(state.observation),
                                    "kind": .string(state.kind.rawValue),
                                    "rhythm": try state.rhythm.map(ContextCodec.encode) ?? .null,
                                    "selection": try state.selection.map(ContextCodec.encode) ?? .null])
                }
            } catch { return ContextCodec.error(error) }
        }
        if Self.producerKind == .rhythm {
            await registerSet(key: "context.configure", owner: owner, input: ContextProducerSchemas.rhythm(),
                returns: ContextSchemas.acknowledgement(), permissions: ["-w--"],
                description: .string("Configure local wall-clock windows. Labels mean scheduled context, not performed activities.")) { [weak self] requester, value in
                guard let self else { return .null }
                guard await self.requesterProvesOwnership(requester) else { return .string("denied") }
                do {
                    let rhythm = try ContextCodec.decode(value, as: ContextRhythm.self)
                    return try self.change { state, now in try state.configure(rhythm, at: now) }
                } catch { return ContextCodec.error(error) }
            }
        } else {
            await registerSet(key: "context.select", owner: owner, input: ContextProducerSchemas.selection(),
                returns: ContextSchemas.acknowledgement(), permissions: ["-w--"],
                description: .string("Explicit place or presence with expiry (at most seven days). Empty labels clear to unknown. Presence never implies a relationship.")) { [weak self] requester, value in
                guard let self else { return .null }
                guard await self.requesterProvesOwnership(requester) else { return .string("denied") }
                do {
                    let selection = try ContextCodec.decode(value, as: ContextSelection.self)
                    return try self.change { state, now in try state.select(selection, at: now) }
                } catch { return ContextCodec.error(error) }
            }
        }
    }

    private func storageURL() throws -> URL {
        guard let root = CellBase.documentRootPath, !root.isEmpty else { throw ContextProducerError.missingStorageRoot }
        let directory = try CellStoragePathPolicy.component("ContextProducers", under: URL(fileURLWithPath: root, isDirectory: true))
        return try CellStoragePathPolicy.filename(uuid + ".json", under: directory)
    }
    private func loadLocked(force: Bool = false) throws {
        guard force || producerState == nil else { return }
        let url = try storageURL()
        do {
            let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
            let state = try decoder.decode(ContextProducerState.self, from: Data(contentsOf: url))
            try state.validate(at: Date(), kind: Self.producerKind)
            guard state.observation.revision >= minimumPersistedRevision else { throw ContextProducerError.invalidState }
            producerState = state
            minimumPersistedRevision = state.observation.revision
        } catch {
            let error = error as NSError
            guard error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError else { throw error }
            guard minimumPersistedRevision == 0 else { throw ContextProducerError.invalidState }
            producerState = ContextProducerState(kind: Self.producerKind)
        }
    }
    private func change(_ mutation: (inout ContextProducerState, Date) throws -> Bool) throws -> ValueType {
        try producerQueue.sync {
            // Reload the same durable ID before retrying an uncertain write.
            try loadLocked(force: true)
            guard var candidate = producerState else { throw ContextProducerError.invalidState }
            let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
            let changed = try mutation(&candidate, now)
            if changed { try commitLocked(candidate) }
            armLocked(now: now)
            return .object(["status": .string("ok")])
        }
    }
    private func refreshLocked() throws {
        try loadLocked(force: true)
        guard var candidate = producerState else { throw ContextProducerError.invalidState }
        let now = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        if try candidate.refresh(at: now) { try commitLocked(candidate) }
        armLocked(now: now)
    }
    private func commitLocked(_ candidate: ContextProducerState) throws {
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        let bytes = try encoder.encode(candidate)
        let url = try storageURL()
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bytes.write(to: url, options: .atomic)
        // Do not acknowledge an uncertain write or publish an unpersisted revision.
        guard try Data(contentsOf: url) == bytes else { throw ContextProducerError.invalidState }
        producerState = candidate
        minimumPersistedRevision = candidate.observation.revision
        let value = try ContextCodec.encode(candidate.observation)
        guard case let .object(object) = value else { throw ContextProducerError.invalidState }
        var event = FlowElement(title: "Context changed", content: .object(object), properties: .init(type: .event, contentType: .object))
        event.topic = "context.observation.changed"
        producerEmitter?(event)
    }
    private func armLocked(now: Date) {
        boundaryTask?.cancel(); boundaryTask = nil
        wakeGeneration = UUID()
        guard let deadline = producerState?.nextWake(after: now) else { return }
        let generation = wakeGeneration
        // Absolute date is recomputed on each access and after wake (including resume).
        let delay = max(0.05, deadline.timeIntervalSinceNow)
        boundaryTask = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(min(delay, 86400 * 8) * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.boundaryReached(generation)
        }
    }
    private func boundaryReached(_ generation: UUID) {
        producerQueue.sync {
            guard generation == wakeGeneration else { return }
            do { try refreshLocked() }
            catch { CellBase.diagnosticLog("Context producer boundary failed: \(error)", domain: .lifecycle) }
        }
    }
}
public final class PlaceContextCell: ContextProducerCell {
    public override class var producerKind: ContextProducerKind { .place }
}
public final class SocialPresenceContextCell: ContextProducerCell {
    public override class var producerKind: ContextProducerKind { .presence }
}
public final class TimeRhythmContextCell: ContextProducerCell {
    public override class var producerKind: ContextProducerKind { .rhythm }
}

public enum ContextProducerSchemas {
    private static let string = ExploreContract.schema(type: "string")
    private static let integer = ExploreContract.schema(type: "integer")
    private static let strings = ExploreContract.listSchema(item: string)
    public static func selection() -> ValueType {
        ExploreContract.objectSchema(properties: ["labels": strings, "validUntil": ExploreContract.oneOfSchema(options: [string, .null])],
                                     requiredKeys: ["labels"], description: "ISO8601 validUntil required for nonempty labels; empty clears context.")
    }
    public static func rhythm() -> ValueType {
        let window = ExploreContract.objectSchema(properties: ["label": string, "weekdays": ExploreContract.listSchema(item: integer),
            "startMinute": integer, "endMinute": integer], requiredKeys: ["label", "weekdays", "startMinute", "endMinute"])
        return ExploreContract.objectSchema(properties: ["enabled": ExploreContract.schema(type: "bool"), "timeZone": string,
            "windows": ExploreContract.listSchema(item: window)], requiredKeys: ["enabled", "timeZone", "windows"])
    }
    public static func snapshot() -> ValueType {
        let observation = ExploreContract.objectSchema(properties: ["schemaVersion": integer, "revision": integer,
            "configurationRevision": integer, "observedAt": string, "validUntil": string, "transition": string, "labels": strings],
            requiredKeys: ["schemaVersion", "revision", "configurationRevision", "observedAt", "validUntil", "transition", "labels"])
        return ExploreContract.objectSchema(properties: ["observation": observation, "kind": string,
            "rhythm": ExploreContract.oneOfSchema(options: [rhythm(), .null]),
            "selection": ExploreContract.oneOfSchema(options: [selection(), .null])], requiredKeys: ["observation", "kind", "rhythm", "selection"])
    }
}
