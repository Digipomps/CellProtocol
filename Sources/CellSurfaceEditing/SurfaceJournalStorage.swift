// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

public enum SurfaceStorageError: Error, Equatable, Sendable {
    /// The name is taken. Nothing was written.
    case alreadyExists(String)
}

/// Storage that can add and read, and has no way to replace or delete.
public protocol SurfaceJournalStorage: Sendable {
    func names() async throws -> [String]
    func read(_ name: String) async throws -> Data
    /// Must be all or nothing, and must throw `alreadyExists` instead of replacing.
    func create(_ name: String, data: Data) async throws
}

/// One file per entry in a directory the host chooses, such as the cell's own.
public struct DirectorySurfaceJournalStorage: SurfaceJournalStorage {
    private let directory: URL
    private static let temporaryPrefix = ".surface-tmp-"

    public init(directory: URL) {
        self.directory = directory
    }

    public func names() async throws -> [String] {
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        return try FileManager.default.contentsOfDirectory(atPath: directory.path)
            .filter { $0.hasPrefix(Self.temporaryPrefix) == false }
    }

    public func read(_ name: String) async throws -> Data {
        try Data(contentsOf: directory.appendingPathComponent(name))
    }

    public func create(_ name: String, data: Data) async throws {
        let files = FileManager.default
        try files.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(name)
        let temporary = directory.appendingPathComponent(Self.temporaryPrefix + UUID().uuidString)
        defer { try? files.removeItem(at: temporary) }
        try data.write(to: temporary)
        let handle = try FileHandle(forWritingTo: temporary)
        try handle.synchronize()
        try handle.close()
        // A hard link appears complete or not at all, and fails when the name exists.
        do {
            try files.linkItem(at: temporary, to: target)
        } catch {
            if files.fileExists(atPath: target.path) { throw SurfaceStorageError.alreadyExists(name) }
            throw error
        }
    }
}
