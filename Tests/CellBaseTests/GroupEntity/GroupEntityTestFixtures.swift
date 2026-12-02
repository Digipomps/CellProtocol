// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#else
import Crypto
#endif
import XCTest
@testable import CellBase

/// The group the fixtures describe. CellBase names no group; a test does.
enum FixtureGroup {
    static let anchorID = "entity:ifi-informasjonssystemer"
    static let cellName = "InformasjonssystemerGroup"
    static let vaultCellName = "InformasjonssystemerVault"
    static let endpoint = "cell:///InformasjonssystemerGroup"
    static let vaultEndpoint = "cell:///InformasjonssystemerVault"
    static let identityContext = "entity:ifi-informasjonssystemer"
    static let custodianContext = "entity:ifi-informasjonssystemer:custodian"
    static let displayName = "Informasjonssystemer (Ifi, UiO)"
    static let credentialType = "InformasjonssystemerRoleCredential"
    static let purposePrefix = "purpose://candidate.informasjonssystemer-gruppeentitet."
    static let timeZoneID = "Europe/Oslo"
    static let roles = GroupRoleCatalogue.closed([
        GroupRole(id: "student", label: "Student"),
        GroupRole(id: "researcher", label: "Forsker (researcher)"),
        GroupRole(id: "supervisor", label: "Veileder (supervisor)"),
    ])

    static let sealedAt = "2026-12-01T00:00:00Z"
    static let genesisOpenUntil = "2026-12-08T00:00:00Z"
    /// Inside the genesis window.
    static let duringGenesis = ISO8601DateFormatter().date(from: "2026-12-02T12:00:00Z")!
    /// After it.
    static let afterGenesis = ISO8601DateFormatter().date(from: "2026-12-09T12:00:00Z")!

    static var anchor: GroupAnchor { try! GroupAnchor(validating: anchorID) }
    static var names: GroupNames { try! GroupNames(validatingGroup: cellName, vault: vaultCellName) }

    /// `Fixtures/` beside this file, in the repository and in the Linux gate.
    static func fixtureURL(_ name: String, file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures", isDirectory: true)
            .appendingPathComponent(name)
    }

    /// The package root: three levels above this folder, in both layouts.
    static func packageRoot(file: StaticString = #filePath) -> URL {
        URL(fileURLWithPath: "\(file)")
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}

struct GroupEntityTestTimeout: Error, CustomStringConvertible {
    var what: String
    var description: String { "timed out: \(what)" }
}

/// The first result handed in wins; later ones are dropped.
final class GroupEntityTimeoutRace<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var result: Result<T, Error>?
    private var continuation: CheckedContinuation<T, Error>?

    func finish(_ outcome: Result<T, Error>) {
        lock.lock()
        guard result == nil else {
            lock.unlock()
            return
        }
        result = outcome
        let waiting = continuation
        continuation = nil
        lock.unlock()
        waiting?.resume(with: outcome)
    }

    func value() async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            lock.lock()
            if let result {
                lock.unlock()
                continuation.resume(with: result)
            } else {
                self.continuation = continuation
                lock.unlock()
            }
        }
    }
}

/// What the suites of the pure group types share: identities with real keys,
/// a definition for the fixture group, and the definition as file JSON.
class GroupEntityPureTestCase: XCTestCase {
    var identityVault: EphemeralIdentityVault!

    override func setUp() async throws {
        try await super.setUp()
        identityVault = EphemeralIdentityVault()
    }

    override func tearDown() async throws {
        identityVault = nil
        try await super.tearDown()
    }

    func identity(_ context: String) async throws -> Identity {
        guard let identity = await identityVault.identity(for: context, makeNewIfNotFound: true) else {
            throw IdentityVaultError.noVaultIdentity
        }
        return identity
    }

    func descriptor(_ identity: Identity) throws -> IdentityPublicKeyDescriptor {
        try IdentityLinkProtocolService.descriptor(for: identity)
    }

    struct Parties {
        var founders: [Identity]
        var custodian: Identity
        var cellOwner: Identity
    }

    /// Founders, the group's cell owner and the custodian, each under the
    /// identity context a host looks them up by.
    func makeParties(founderNames: [String] = ["kjetil"], anchor: GroupAnchor = FixtureGroup.anchor) async throws -> Parties {
        var founders: [Identity] = []
        for name in founderNames {
            founders.append(try await identity("founder:\(name)"))
        }
        return Parties(
            founders: founders,
            custodian: try await identity(anchor.custodianContext),
            cellOwner: try await identity(anchor.ownerContext)
        )
    }

    func makeDraft(
        _ parties: Parties,
        keyCustody: KeyCustodyRequirement = .softwareTestKeyAllowed,
        genesisOpenUntil: String? = FixtureGroup.genesisOpenUntil
    ) throws -> GroupDefinition.Draft {
        GroupDefinition.Draft(
            anchor: FixtureGroup.anchor,
            names: FixtureGroup.names,
            displayName: FixtureGroup.displayName,
            credentialType: FixtureGroup.credentialType,
            ownershipTemplateID: OwnershipAgreement.rolesOneGovernanceAll.templateID,
            sealedAt: FixtureGroup.sealedAt,
            timeZoneID: FixtureGroup.timeZoneID,
            initialRoles: FixtureGroup.roles,
            purposePrefix: FixtureGroup.purposePrefix,
            founders: try parties.founders.map(descriptor),
            custodianKey: try descriptor(parties.custodian),
            cellOwnerKey: try descriptor(parties.cellOwner),
            keyCustody: keyCustody,
            trust: .pinned(genesisOpenUntil: genesisOpenUntil)
        )
    }

    func makeDefinition(
        _ parties: Parties,
        keyCustody: KeyCustodyRequirement = .softwareTestKeyAllowed,
        genesisOpenUntil: String? = FixtureGroup.genesisOpenUntil
    ) throws -> GroupDefinition {
        try GroupDefinition(validating: try makeDraft(parties, keyCustody: keyCustody, genesisOpenUntil: genesisOpenUntil))
    }

    /// A second, unrelated group with its own keys.
    func makeOtherDefinition(slug: String = "another-group", displayName: String = "Another group") async throws -> GroupDefinition {
        let anchor = try GroupAnchor(slug: slug)
        return try GroupDefinition(validating: GroupDefinition.Draft(
            anchor: anchor,
            displayName: displayName,
            credentialType: "AnotherRoleCredential",
            ownershipTemplateID: OwnershipAgreement.oneAlone.templateID,
            sealedAt: FixtureGroup.sealedAt,
            timeZoneID: "UTC",
            initialRoles: .open,
            purposePrefix: "purpose://test.\(slug).",
            founders: [try descriptor(try await identity("founder:\(slug)"))],
            custodianKey: try descriptor(try await identity(anchor.custodianContext)),
            cellOwnerKey: try descriptor(try await identity(anchor.ownerContext)),
            keyCustody: .nonExportableRequired,
            trust: .pinned(genesisOpenUntil: nil)
        ))
    }

    func descriptorJSON(_ descriptor: IdentityPublicKeyDescriptor) -> [String: Any] {
        var object: [String: Any] = [
            "uuid": descriptor.uuid,
            "publicKey": descriptor.publicKey.base64EncodedString(),
            "algorithm": descriptor.algorithm.rawValue,
            "curveType": descriptor.curveType.rawValue,
        ]
        if let displayName = descriptor.displayName {
            object["displayName"] = displayName
        }
        return object
    }

    /// The definition as the JSON object a deploy would write, built by hand
    /// and not by the code under test.
    func definitionJSON(_ definition: GroupDefinition) -> [String: Any] {
        var object: [String: Any] = [
            "anchorID": definition.anchor.id,
            "names": ["group": definition.names.group, "vault": definition.names.vault],
            "displayName": definition.displayName,
            "credentialType": definition.credentialType,
            "founders": definition.founders.map(descriptorJSON),
            "custodianKey": descriptorJSON(definition.custodianKey),
            "cellOwnerKey": descriptorJSON(definition.cellOwnerKey),
            "ownershipTemplateID": definition.ownershipTemplateID,
            "sealedAt": definition.sealedAt,
            "timeZoneID": definition.timeZoneID,
            "purposePrefix": definition.purposePrefix,
            "keyCustody": definition.keyCustody.rawValue,
        ]
        switch definition.initialRoles {
        case .open:
            object["initialRoles"] = ["mode": "open"]
        case .closed(let roles):
            object["initialRoles"] = ["mode": "closed", "roles": roles.map { ["id": $0.id, "label": $0.label] }] as [String: Any]
        }
        if definition.messages.sentences.isEmpty == false {
            object["messages"] = Dictionary(uniqueKeysWithValues: definition.messages.sentences.map { ($0.key.rawValue, $0.value) })
        }
        if case .pinned(let until?) = definition.trust {
            object["genesisOpenUntil"] = until
        }
        return object
    }

    func jsonData(_ object: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    func assertRefused(
        _ expected: GroupDefinitionError,
        _ object: [String: Any],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let data = try jsonData(object)
        XCTAssertThrowsError(try GroupDefinition.decode(data), file: file, line: line) { error in
            XCTAssertEqual(error as? GroupDefinitionError, expected, file: file, line: line)
        }
    }

    func assertRefused(
        _ expected: GroupDefinitionError,
        _ draft: GroupDefinition.Draft,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertThrowsError(try GroupDefinition(validating: draft), file: file, line: line) { error in
            XCTAssertEqual(error as? GroupDefinitionError, expected, file: file, line: line)
        }
    }

    func withTimeout<T: Sendable>(
        seconds: Double,
        _ what: String,
        _ body: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let race = GroupEntityTimeoutRace<T>()
        let work = Task {
            do {
                race.finish(.success(try await body()))
            } catch {
                race.finish(.failure(error))
            }
        }
        let timer = Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if Task.isCancelled == false {
                race.finish(.failure(GroupEntityTestTimeout(what: what)))
            }
        }
        defer {
            work.cancel()
            timer.cancel()
        }
        return try await race.value()
    }
}

/// See `GroupNamingTests.testTextRulesAreTheSameOnEveryRuntime`.
enum GroupTextRulesDigest {
    static let expectedSHA256Hex = "497c6a86727114ba71af2a050369744984a24e0e3faf7e5fa6b5818c2a2f47ce"

    /// Computed once: it walks every scalar.
    static let computed = compute()

    static func compute() -> String {
        var hasher = SHA256()
        var lines = 0
        var block = ""
        for value: UInt32 in 0...0x10FFFF {
            guard let scalar = Unicode.Scalar(value) else { continue }
            let text = String(scalar)
            guard GroupNameRules.hasUnprintableInDisplayText("a" + text) == false else { continue }
            let folded = GroupNameFolding.fold(text).unicodeScalars.map { String($0.value, radix: 16) }.joined(separator: " ")
            block += "\(String(value, radix: 16));\(folded)\n"
            lines += 1
            if lines % 4096 == 0 {
                hasher.update(data: Data(block.utf8))
                block = ""
            }
        }
        hasher.update(data: Data(block.utf8))
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
