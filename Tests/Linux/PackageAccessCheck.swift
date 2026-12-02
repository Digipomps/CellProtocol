// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

// Reads `swift package dump-package` from standard input and fails when a
// target other than CellBase, CellBaseTestSupport or a test target takes
// package access. CellBase's package-level test API (the group entity's
// clocked test host) is then out of reach of every production target in
// this package, also of one added later with default settings.
//
//   swift package dump-package | swift Tests/Linux/PackageAccessCheck.swift

import Foundation

let allowed: Set<String> = ["CellBase", "CellBaseTestSupport"]
let input = FileHandle.standardInput.readDataToEndOfFile()
guard let manifest = try? JSONSerialization.jsonObject(with: input) as? [String: Any],
      let targets = manifest["targets"] as? [[String: Any]], targets.isEmpty == false else {
    FileHandle.standardError.write(Data("PackageAccessCheck: no targets in the manifest dump\n".utf8))
    exit(2)
}
var offending: [String] = []
for target in targets {
    guard let name = target["name"] as? String else {
        FileHandle.standardError.write(Data("PackageAccessCheck: a target without a name\n".utf8))
        exit(2)
    }
    let type = target["type"] as? String ?? ""
    // A manifest that does not say takes the default, which is access.
    let packageAccess = target["packageAccess"] as? Bool ?? true
    if packageAccess, type != "test", allowed.contains(name) == false {
        offending.append(name)
    }
}
if offending.isEmpty == false {
    FileHandle.standardError.write(Data(
        "Targets with package access that may not have it: \(offending.sorted().joined(separator: ", "))\n".utf8))
    exit(1)
}
print("PackageAccessCheck: \(targets.count) targets, package access only for CellBase, CellBaseTestSupport and tests")
