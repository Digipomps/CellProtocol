// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public struct VaultNoteRecord: Codable, Equatable {
    public var id: String
    public var slug: String?
    public var title: String
    public var content: String
    public var tags: [String]
    public var createdAtEpochMs: Int
    public var updatedAtEpochMs: Int
    /// Folder, `/`-separated, no leading slash. Nil or empty = top of the vault.
    public var path: String?

    public init(
        id: String,
        slug: String? = nil,
        title: String,
        content: String,
        tags: [String] = [],
        createdAtEpochMs: Int,
        updatedAtEpochMs: Int,
        path: String? = nil
    ) {
        self.id = id
        self.slug = slug
        self.title = title
        self.content = content
        self.tags = tags
        self.createdAtEpochMs = createdAtEpochMs
        self.updatedAtEpochMs = updatedAtEpochMs
        self.path = path
    }
}

/// A deleted note, kept with its links until it is restored or the trash period ends.
public struct VaultTrashedNote: Codable, Equatable {
    public var note: VaultNoteRecord
    public var links: [VaultLinkRecord]
    public var deletedAtEpochMs: Int
    public var purgeAtEpochMs: Int

    public init(note: VaultNoteRecord, links: [VaultLinkRecord], deletedAtEpochMs: Int, purgeAtEpochMs: Int) {
        self.note = note
        self.links = links
        self.deletedAtEpochMs = deletedAtEpochMs
        self.purgeAtEpochMs = purgeAtEpochMs
    }
}

public struct VaultLinkRecord: Codable, Equatable, Hashable {
    public var fromNoteID: String
    public var toNoteID: String
    public var relationship: String
    public var createdAtEpochMs: Int
    /// Target outside this vault, e.g. `wb:HD-0741` or a cell reference. When set,
    /// `toNoteID` is empty and the link counts as external.
    public var toRef: String?

    public init(fromNoteID: String, toNoteID: String, relationship: String = "wiki", createdAtEpochMs: Int, toRef: String? = nil) {
        self.fromNoteID = fromNoteID
        self.toNoteID = toNoteID
        self.relationship = relationship
        self.createdAtEpochMs = createdAtEpochMs
        self.toRef = toRef
    }

    public var isExternal: Bool { !(toRef ?? "").isEmpty }
}

public struct VaultStatePayload: Codable, Equatable {
    public static let currentSchemaVersion = "haven.vault.state.v1"

    public var status: String
    public var cell: String
    public var schemaVersion: String
    public var stateVersion: Int
    public var noteCount: Int
    public var linkCount: Int
    public var notes: [VaultNoteRecord]
    public var links: [VaultLinkRecord]
    public var operations: [String]
    public var updatedAtEpochMs: Int
    /// Deleted notes still in the trash. Nil in snapshots from older vaults.
    public var trash: [VaultTrashedNote]?

    public init(
        status: String = "ok",
        cell: String = "VaultCell",
        schemaVersion: String = VaultStatePayload.currentSchemaVersion,
        stateVersion: Int,
        noteCount: Int,
        linkCount: Int,
        notes: [VaultNoteRecord],
        links: [VaultLinkRecord],
        operations: [String],
        updatedAtEpochMs: Int,
        trash: [VaultTrashedNote]? = nil
    ) {
        self.status = status
        self.cell = cell
        self.schemaVersion = schemaVersion
        self.stateVersion = stateVersion
        self.noteCount = noteCount
        self.linkCount = linkCount
        self.notes = notes
        self.links = links
        self.operations = operations
        self.updatedAtEpochMs = updatedAtEpochMs
        self.trash = trash
    }
}

public struct VaultMutationEvent: Codable {
    public static let currentSchemaVersion = "haven.vault.mutation.v1"

    public var schemaVersion: String
    public var stateVersion: Int
    public var operation: String
    public var recordKind: String
    public var recordID: String
    public var result: ValueType
    public var emittedAtEpochMs: Int

    public init(
        schemaVersion: String = VaultMutationEvent.currentSchemaVersion,
        stateVersion: Int,
        operation: String,
        recordKind: String,
        recordID: String,
        result: ValueType,
        emittedAtEpochMs: Int
    ) {
        self.schemaVersion = schemaVersion
        self.stateVersion = stateVersion
        self.operation = operation
        self.recordKind = recordKind
        self.recordID = recordID
        self.result = result
        self.emittedAtEpochMs = emittedAtEpochMs
    }
}

public enum VaultSortBy: String, Codable {
    case id
    case title
    case createdAt
    case updatedAt
}

public struct VaultQuery: Codable, Equatable {
    public var ids: [String]?
    public var text: String?
    public var tags: [String]?
    public var limit: Int?
    public var offset: Int?
    public var sortBy: VaultSortBy?
    public var descending: Bool?
    /// Only notes in this folder (and, with `includeSubfolders`, below it). Empty string = top level.
    public var path: String?
    public var includeSubfolders: Bool?

    public init(
        path: String? = nil,
        includeSubfolders: Bool? = nil,
        ids: [String]? = nil,
        text: String? = nil,
        tags: [String]? = nil,
        limit: Int? = nil,
        offset: Int? = nil,
        sortBy: VaultSortBy? = nil,
        descending: Bool? = nil
    ) {
        self.path = path
        self.includeSubfolders = includeSubfolders
        self.ids = ids
        self.text = text
        self.tags = tags
        self.limit = limit
        self.offset = offset
        self.sortBy = sortBy
        self.descending = descending
    }
}

public struct VaultFieldError: Codable, Equatable {
    public var field: String
    public var code: String
    public var message: String

    public init(field: String, code: String, message: String) {
        self.field = field
        self.code = code
        self.message = message
    }
}

public struct VaultCellErrorPayload: Codable, Equatable {
    public var status: String
    public var operation: String
    public var code: String
    public var message: String
    public var fieldErrors: [VaultFieldError]

    enum CodingKeys: String, CodingKey {
        case status
        case operation
        case code
        case message
        case fieldErrors = "field_errors"
    }

    public init(
        status: String = "error",
        operation: String,
        code: String,
        message: String,
        fieldErrors: [VaultFieldError] = []
    ) {
        self.status = status
        self.operation = operation
        self.code = code
        self.message = message
        self.fieldErrors = fieldErrors
    }
}
