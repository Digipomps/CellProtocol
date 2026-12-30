// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
import Crypto

/// One saved state of a surface. Versions are added, never changed.
public struct SurfaceVersion: Equatable, Sendable {
    public var number: Int
    /// The CellConfiguration as JSON. The host encodes and decodes it, so one
    /// version this build cannot decode does not hide the others.
    public var configurationJSON: String
    public var author: SurfaceActor
    public var createdAt: Date
    /// The version it was made from. Nil for the first.
    public var basedOn: Int?
    /// The version whose content was brought back, when this is a restore.
    public var restoredFrom: Int?
}

public struct SurfacePublication: Equatable, Sendable {
    public var version: Int
    public var publishedBy: SurfaceActor
    public var approvals: Set<SurfaceActor>
    public var at: Date
}

public struct PendingSurfaceAgreement: Equatable, Sendable {
    public var id: Int
    public var agreement: SurfaceAgreement
    public var proposedBy: SurfaceActor
    public var approvals: Set<SurfaceActor>
}

/// What an editor, approver or the owner sees.
public struct SurfaceWorkspace: Equatable, Sendable {
    public var versions: [SurfaceVersion]
    public var publications: [SurfacePublication]
    public var approvals: [Int: Set<SurfaceActor>]
    public var agreement: SurfaceAgreement
    public var pendingAgreement: PendingSurfaceAgreement?

    public var latest: SurfaceVersion? { versions.last }
    public var publishedVersion: Int? { publications.last?.version }
}

public enum SurfaceEditingError: Error, Equatable, Sendable {
    case notAuthorized
    /// Someone saved in between. Nothing was written.
    case staleVersion(expected: Int?, actual: Int?)
    case unknownVersion(Int)
    case alreadyPublished(Int)
    case approvalMissing
    case invalidConfiguration(String)
    /// The surface already has versions, so an old file is not read in again.
    case notEmpty
    case noPendingAgreement
    /// Another write came first. Nothing was written; read again and decide anew.
    case conflict
    /// A stored entry is missing or damaged. It is left as it is, and nothing is
    /// written on top of it.
    case unreadable(entry: String, reason: String)
}

/// Draft, approval, publication, versions and agreement for one surface.
///
/// The state is the sum of numbered entries that are only ever added. Each entry
/// carries the hash of the one before, so a missing or altered entry is noticed.
/// Entries missing from the end cannot be noticed from the files alone.
///
/// The host cell passes its own owner and an authenticated requester. The journal
/// never stores or changes who owns the cell.
public actor SurfaceJournal {
    /// Returns a reason to refuse the configuration, or nil.
    public typealias Validator = @Sendable (_ configurationJSON: String) -> String?

    private enum Body: Codable {
        case imported(configurationJSON: String)
        case saved(configurationJSON: String, basedOn: Int?, restoredFrom: Int?)
        case approved(version: Int)
        case published(version: Int, approvals: Set<SurfaceActor>)
        case agreementProposed(SurfaceAgreement)
        case agreementApproved(proposal: Int)
    }

    private struct Entry: Codable {
        var schema: String
        var surfaceID: String
        var sequence: Int
        var previousHash: String?
        var at: Date
        var actor: SurfaceActor
        /// The change came from the cell's owner, who may set the agreement alone.
        var byOwner: Bool
        var body: Body
    }

    private struct State {
        var sequence = 0
        var lastHash: String?
        var versions: [SurfaceVersion] = []
        var publications: [SurfacePublication] = []
        var approvals: [Int: Set<SurfaceActor>] = [:]
        var agreements: [(from: Date, agreement: SurfaceAgreement)] = []
        var pending: PendingSurfaceAgreement?
    }

    private static let schema = "haven.surface-journal.v1"

    private let surfaceID: String
    private let owner: SurfaceActor
    private let storage: any SurfaceJournalStorage
    private let validate: Validator
    private let now: @Sendable () -> Date
    private let prefix: String

    /// `surfaceID` must be unique within the storage. Cells of the same name can
    /// share a directory, so include the cell's UUID.
    public init(
        surfaceID: String,
        owner: SurfaceActor,
        storage: any SurfaceJournalStorage,
        now: @escaping @Sendable () -> Date = { Date() },
        validate: @escaping Validator
    ) {
        self.surfaceID = surfaceID
        self.owner = owner
        self.storage = storage
        self.now = now
        self.validate = validate
        self.prefix = "surface-" + Self.hash(Data(surfaceID.utf8)).prefix(24) + "-"
    }

    // MARK: Reading

    /// What everyone sees. Nil when nothing is published.
    public func published() async throws -> SurfaceVersion? {
        let state = try await load()
        return state.publications.last.flatMap { version($0.version, in: state) }
    }

    /// Drafts and history, for those the agreement names and the owner.
    public func workspace(for actor: SurfaceActor) async throws -> SurfaceWorkspace {
        let state = try await load()
        let agreement = agreement(in: state)
        guard actor == owner || agreement.editors.contains(actor) || agreement.approvers.contains(actor) else {
            throw SurfaceEditingError.notAuthorized
        }
        return SurfaceWorkspace(
            versions: state.versions, publications: state.publications, approvals: state.approvals,
            agreement: agreement, pendingAgreement: state.pending
        )
    }

    // MARK: Changing the surface

    /// Reads a surface saved the old way in as version 1. It is already live, so it
    /// counts as published. The old file is the host's and is not touched here.
    @discardableResult
    public func importExisting(_ configurationJSON: String, by actor: SurfaceActor) async throws -> SurfaceVersion {
        let state = try await load()
        guard actor == owner else { throw SurfaceEditingError.notAuthorized }
        guard state.versions.isEmpty else { throw SurfaceEditingError.notEmpty }
        try check(configurationJSON)
        return try latest(await append(.imported(configurationJSON: configurationJSON), by: actor, to: state))
    }

    @discardableResult
    public func saveDraft(_ configurationJSON: String, expectedVersion: Int?, by actor: SurfaceActor) async throws -> SurfaceVersion {
        let state = try await load()
        try requireEditor(actor, in: state)
        try requireLatest(expectedVersion, in: state)
        try check(configurationJSON)
        let body = Body.saved(configurationJSON: configurationJSON, basedOn: expectedVersion, restoredFrom: nil)
        return try latest(await append(body, by: actor, to: state))
    }

    /// Brings back an older version as a new draft. Nothing in between is removed.
    @discardableResult
    public func restore(version number: Int, expectedVersion: Int, by actor: SurfaceActor) async throws -> SurfaceVersion {
        let state = try await load()
        try requireEditor(actor, in: state)
        try requireLatest(expectedVersion, in: state)
        guard let old = version(number, in: state) else { throw SurfaceEditingError.unknownVersion(number) }
        try check(old.configurationJSON)
        let body = Body.saved(configurationJSON: old.configurationJSON, basedOn: number, restoredFrom: number)
        return try latest(await append(body, by: actor, to: state))
    }

    /// Approves exactly this version. A later save needs its own approval.
    public func approve(version number: Int, by actor: SurfaceActor) async throws {
        let state = try await load()
        guard agreement(in: state).approvers.contains(actor) else { throw SurfaceEditingError.notAuthorized }
        try requireLatest(number, in: state)
        guard state.approvals[number]?.contains(actor) != true else { return }
        _ = try await append(.approved(version: number), by: actor, to: state)
    }

    /// Makes the latest version the one everyone sees. An approver who publishes
    /// also approves. Only approvals from people who are approvers now count.
    @discardableResult
    public func publish(version number: Int, by actor: SurfaceActor) async throws -> SurfaceVersion {
        let state = try await load()
        let agreement = agreement(in: state)
        guard agreement.editors.contains(actor) || agreement.approvers.contains(actor) else {
            throw SurfaceEditingError.notAuthorized
        }
        try requireLatest(number, in: state)
        guard let version = version(number, in: state) else { throw SurfaceEditingError.unknownVersion(number) }
        guard state.publications.last?.version != number else { throw SurfaceEditingError.alreadyPublished(number) }
        try check(version.configurationJSON)
        var approvals = state.approvals[number] ?? []
        if agreement.approvers.contains(actor) { approvals.insert(actor) }
        approvals.formIntersection(agreement.approvers)
        guard agreement.publishing.isSatisfied(
            authors: unpublishedAuthors(of: version, in: state), approvals: approvals, approvers: agreement.approvers
        ) else { throw SurfaceEditingError.approvalMissing }
        _ = try await append(.published(version: number, approvals: approvals), by: actor, to: state)
        return version
    }

    // MARK: Agreement

    /// Proposes a new agreement. It applies at once when the owner proposes it, or
    /// when the proposer alone meets the current agreement's `governance`.
    /// Returns true when it applies.
    @discardableResult
    public func proposeAgreement(_ proposal: SurfaceAgreement, by actor: SurfaceActor) async throws -> Bool {
        let state = try await load()
        guard actor == owner || agreement(in: state).approvers.contains(actor) else {
            throw SurfaceEditingError.notAuthorized
        }
        try proposal.validate()
        return try await append(.agreementProposed(proposal), by: actor, to: state).pending == nil
    }

    @discardableResult
    public func approveAgreement(proposal id: Int, by actor: SurfaceActor) async throws -> Bool {
        let state = try await load()
        guard let pending = state.pending, pending.id == id else { throw SurfaceEditingError.noPendingAgreement }
        guard actor == owner || agreement(in: state).approvers.contains(actor) else {
            throw SurfaceEditingError.notAuthorized
        }
        guard actor == owner || pending.approvals.contains(actor) == false else { return false }
        return try await append(.agreementApproved(proposal: id), by: actor, to: state).pending == nil
    }

    /// Whether a record may be deleted. Every agreement that has applied since the
    /// record was made counts, so taking a condition out does not release old records.
    public func deletionDecision(recordKind: String, recordDate: Date) async throws -> DeletionDecision {
        let state = try await load()
        let moment = now()
        var decision = DeletionDecision.allowed
        var latestEnd = moment
        for (index, item) in state.agreements.enumerated() {
            let ended = index + 1 < state.agreements.count ? state.agreements[index + 1].from : nil
            if let ended, ended <= recordDate { continue }
            for condition in item.agreement.retentions where condition.recordKind == recordKind {
                // An agreement is validated before it is stored, so this can always be computed.
                let until = condition.deletableFrom(recordDate: recordDate) ?? .distantFuture
                if until > latestEnd {
                    latestEnd = until
                    decision = .retained(until: until, reason: condition.reason)
                }
            }
        }
        return decision
    }

    // MARK: Rules

    private func agreement(in state: State) -> SurfaceAgreement {
        state.agreements.last?.agreement ?? .ownerAlone(owner)
    }

    private func requireEditor(_ actor: SurfaceActor, in state: State) throws {
        guard agreement(in: state).editors.contains(actor) else { throw SurfaceEditingError.notAuthorized }
    }

    private func requireLatest(_ expected: Int?, in state: State) throws {
        let actual = state.versions.last?.number
        guard expected == actual else { throw SurfaceEditingError.staleVersion(expected: expected, actual: actual) }
    }

    private func check(_ configurationJSON: String) throws {
        if let reason = validate(configurationJSON) { throw SurfaceEditingError.invalidConfiguration(reason) }
    }

    private func version(_ number: Int, in state: State) -> SurfaceVersion? {
        number >= 1 && number <= state.versions.count ? state.versions[number - 1] : nil
    }

    private func latest(_ state: State) throws -> SurfaceVersion {
        guard let version = state.versions.last else { throw SurfaceEditingError.conflict }
        return version
    }

    /// Everyone whose work is in this version and has not been published before.
    /// Otherwise a trivial save by one person would hide another's change.
    private func unpublishedAuthors(of version: SurfaceVersion, in state: State) -> Set<SurfaceActor> {
        let published = Set(state.publications.map(\.version))
        var authors: Set<SurfaceActor> = [version.author]
        var next = version.basedOn
        while let number = next, published.contains(number) == false, let earlier = self.version(number, in: state) {
            authors.insert(earlier.author)
            next = earlier.basedOn
        }
        return authors
    }

    // MARK: Journal

    private func name(_ sequence: Int) -> String {
        prefix + String(repeating: "0", count: max(0, 8 - String(sequence).count)) + String(sequence) + ".json"
    }

    private func load() async throws -> State {
        let stored = Set(try await storage.names().filter { $0.hasPrefix(prefix) })
        var state = State()
        for sequence in stride(from: 1, through: stored.count, by: 1) {
            let entryName = name(sequence)
            guard stored.contains(entryName) else {
                throw SurfaceEditingError.unreadable(entry: entryName, reason: "missing")
            }
            let data: Data
            do { data = try await storage.read(entryName) } catch {
                throw SurfaceEditingError.unreadable(entry: entryName, reason: "could not be read")
            }
            try apply(data, named: entryName, to: &state)
        }
        return state
    }

    private func append(_ body: Body, by actor: SurfaceActor, to state: State) async throws -> State {
        let sequence = state.sequence + 1
        let entry = Entry(
            schema: Self.schema, surfaceID: surfaceID, sequence: sequence, previousHash: state.lastHash,
            at: now(), actor: actor, byOwner: actor == owner, body: body
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(entry)
        var next = state
        // Replayed before it is written, so an entry that cannot be read back is never stored.
        try apply(data, named: name(sequence), to: &next)
        do {
            try await storage.create(name(sequence), data: data)
        } catch SurfaceStorageError.alreadyExists {
            throw SurfaceEditingError.conflict
        }
        return next
    }

    private func apply(_ data: Data, named entryName: String, to state: inout State) throws {
        func refuse(_ reason: String) -> SurfaceEditingError { .unreadable(entry: entryName, reason: reason) }
        guard let entry = try? JSONDecoder().decode(Entry.self, from: data) else { throw refuse("damaged") }
        guard entry.schema == Self.schema else { throw refuse("unknown format \(entry.schema)") }
        guard entry.surfaceID == surfaceID, entry.sequence == state.sequence + 1 else { throw refuse("belongs elsewhere") }
        guard entry.previousHash == state.lastHash else { throw refuse("does not follow the entry before") }

        switch entry.body {
        case .imported(let json):
            state.versions.append(SurfaceVersion(
                number: state.versions.count + 1, configurationJSON: json, author: entry.actor, createdAt: entry.at,
                basedOn: nil, restoredFrom: nil
            ))
            state.publications.append(SurfacePublication(
                version: state.versions.count, publishedBy: entry.actor, approvals: [], at: entry.at
            ))
        case .saved(let json, let basedOn, let restoredFrom):
            state.versions.append(SurfaceVersion(
                number: state.versions.count + 1, configurationJSON: json, author: entry.actor, createdAt: entry.at,
                basedOn: basedOn, restoredFrom: restoredFrom
            ))
        case .approved(let number):
            guard version(number, in: state) != nil else { throw refuse("unknown version") }
            state.approvals[number, default: []].insert(entry.actor)
        case .published(let number, let approvals):
            guard version(number, in: state) != nil else { throw refuse("unknown version") }
            state.publications.append(SurfacePublication(
                version: number, publishedBy: entry.actor, approvals: approvals, at: entry.at
            ))
        case .agreementProposed(let proposal):
            state.pending = PendingSurfaceAgreement(
                id: entry.sequence, agreement: proposal, proposedBy: entry.actor, approvals: [entry.actor]
            )
            settlePending(entry, in: &state)
        case .agreementApproved(let id):
            guard state.pending?.id == id else { throw refuse("unknown proposal") }
            state.pending?.approvals.insert(entry.actor)
            settlePending(entry, in: &state)
        }
        state.sequence = entry.sequence
        state.lastHash = Self.hash(data)
    }

    private func settlePending(_ entry: Entry, in state: inout State) {
        guard let pending = state.pending else { return }
        let current = agreement(in: state)
        let required = current.governance.required(ownerCount: current.approvers.count) ?? Int.max
        guard entry.byOwner || pending.approvals.intersection(current.approvers).count >= required else { return }
        state.agreements.append((from: entry.at, agreement: pending.agreement))
        state.pending = nil
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { byte in
            let hex = String(byte, radix: 16)
            return hex.count == 1 ? "0" + hex : hex
        }.joined()
    }
}
