// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// The file a `downloadsResult` button saves (PDD notathvelv WP8). Same rule as the web
/// renderer (`saveSkeletonDownload` in CellScaffold skeleton-runtime.js): the answer is
/// `{download: {fileName, mimeType, base64}}`, or that object itself.
public struct SkeletonDownload: Equatable, Sendable {
    public var fileName: String
    public var mimeType: String
    public var data: Data

    public init(fileName: String, mimeType: String, data: Data) {
        self.fileName = fileName
        self.mimeType = mimeType
        self.data = data
    }

    /// nil when the answer holds no file; the renderer then says so instead of passing silently.
    public static func from(_ value: ValueType?) -> SkeletonDownload? {
        guard case .object(let answer)? = value else { return nil }
        let file: Object
        if case .object(let nested)? = answer["download"] { file = nested } else { file = answer }
        guard case .string(let base64)? = file["base64"], base64.isEmpty == false,
              let data = Data(base64Encoded: base64) else { return nil }
        func text(_ key: String) -> String? {
            if case .string(let value)? = file[key] {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                return trimmed.isEmpty ? nil : trimmed
            }
            return nil
        }
        // Only the last path component: a cell cannot choose where the file lands.
        let rawName = text("fileName") ?? text("filename") ?? "fil"
        let name = rawName.split(whereSeparator: { $0 == "/" || $0 == "\\" }).last.map(String.init) ?? "fil"
        return SkeletonDownload(fileName: name.isEmpty || name == ".." ? "fil" : name,
                                mimeType: text("mimeType") ?? "application/octet-stream", data: data)
    }
}
