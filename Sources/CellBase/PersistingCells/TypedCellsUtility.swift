// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors


import Foundation

enum TypedCellUtilityError: Error {
    case duplicatedCodingName
}

public class TypedCellUtility: TypedCellProtocol {
    private var decoder = CellJSONCoder()
    var storage: CellStorage
    
    required public init(storage: CellStorage) {
        self.storage = storage
    }
    
    public func register<T: Codable> (name: String, type: T.Type) throws {
        CellBase.diagnosticLog("TypedCellUtility registering \(name) as \(type)", domain: .lifecycle)
        try decoder.register(name: name, type: type)
    }
    
    private static var utility: TypedCellProtocol? {
        guard let typedCellUtility = CellBase.typedCellUtility else {
            CellBase.diagnosticLog("TypedCellUtility missing from CellBase.typedCellUtility", domain: .lifecycle)
            return nil
        }
        return typedCellUtility
    }
    
    public static func loadTypedCellPublisher(with uuid: String) -> Emit? {
        Self.utility?.loadTypedEmitCell(with: uuid)
    }
    
    public static func loadTypedCellPublisher(at path: String) -> Emit? {
        Self.utility?.loadTypedEmitCell(at: path)
    }
    
    
    
    public func loadTypedEmitCell(with uuid: String) -> Emit? {
        guard case .loaded(let cell) = loadTypedEmitCellResult(with: uuid) else {
            return nil
        }
        return cell
    }

    public func loadTypedEmitCellResult(with uuid: String) -> TypedCellLoadResult {
        do {
            return .loaded(try storage.loadEmitCell(with: uuid, decoder: decoder))
        } catch {
            logLoadFailure(error, location: "uuid:\(uuid)")
            return Self.isMissingStoredCell(error) ? .missing : .unavailable
        }
    }
    
    public func loadTypedEmitCell(at path: String) -> Emit? {
        guard case .loaded(let cell) = loadTypedEmitCellResult(at: path) else {
            return nil
        }
        return cell
    }

    public func loadTypedEmitCellResult(at path: String) -> TypedCellLoadResult {
        do {
            return .loaded(try storage.loadEmitCell(at: path, decoder: decoder))
        } catch {
            logLoadFailure(error, location: "path:\(path)")
            return Self.isMissingStoredCell(error) ? .missing : .unavailable
        }
    }
    
    public static func storeAsTypedCell(cellName: String, cell: Codable, uuid: String) {
        Self.utility?.storeAsTypedCell(cellName: cellName, cell: cell, uuid: uuid)
    }

    public static func storeAsTypedCell(
        cellName: String,
        cell: Codable,
        uuid: String,
        options: CellStorageWriteOptions
    ) {
        Self.utility?.storeAsTypedCell(cellName: cellName, cell: cell, uuid: uuid, options: options)
    }
    
    public func storeAsTypedCell(cellName: String, cell: Codable, uuid: String) {
        storeAsTypedCell(
            cellName: cellName,
            cell: cell,
            uuid: uuid,
            options: CellStorageWriteOptions()
        )
    }

    public func storeAsTypedCell(
        cellName: String,
        cell: Codable,
        uuid: String,
        options: CellStorageWriteOptions
    ) {
        do {
            try store(cellName: cellName, cell: cell, uuid: uuid, options: options)
        } catch {
            CellBase.diagnosticLog(
                "Persisting typed cell failed for \(uuid) with error: \(error)",
                domain: .lifecycle
            )
        }
    }

    /// Same write as `storeAsTypedCell`, but the failure reaches the caller.
    /// The resolver uses it wherever a lost write would otherwise turn into a
    /// silently missing Cell at the next start.
    public func storeAsTypedCellChecked(
        cellName: String,
        cell: Codable,
        uuid: String,
        options: CellStorageWriteOptions
    ) throws {
        do {
            try store(cellName: cellName, cell: cell, uuid: uuid, options: options)
        } catch {
            CellBase.diagnosticLog(
                "Persisting typed cell failed for \(uuid) with error: \(error)",
                domain: .lifecycle
            )
            throw error
        }
    }

    /// A write encodes the Cell and then replaces its file. Two writes of the
    /// same Cell must not overlap, or the older state could land last and undo,
    /// for example, a withdrawn membership at the next start.
    private static let writeLocks = (0..<64).map { _ in NSRecursiveLock() }

    private func store(cellName: String, cell: Codable, uuid: String, options: CellStorageWriteOptions) throws {
        let lock = Self.writeLocks[Int(UInt(bitPattern: uuid.hashValue) % UInt(Self.writeLocks.count))]
        try lock.withLock {
            try storage.storeCell(cellName: cellName, cell: cell, uuid: uuid, options: options)
        }
    }

    private func logLoadFailure(_ error: Error, location: String) {
        if Self.isMissingStoredCell(error) {
            CellBase.diagnosticLog("No persisted typed cell at \(location)", domain: .lifecycle)
            return
        }
        CellBase.diagnosticLog(
            "Loading persisted typed cell failed at \(location) with error: \(error)",
            domain: .lifecycle
        )
    }

    private static func isMissingStoredCell(_ error: Error) -> Bool {
        let nsError = error as NSError
        let missingFileCodes: Set<Int> = [
            CocoaError.Code.fileNoSuchFile.rawValue,
            CocoaError.Code.fileReadNoSuchFile.rawValue
        ]
        if nsError.domain == NSCocoaErrorDomain, missingFileCodes.contains(nsError.code) {
            return true
        }

        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? NSError,
           underlying.domain == NSPOSIXErrorDomain,
           underlying.code == 2 {
            return true
        }

        return false
    }
}
