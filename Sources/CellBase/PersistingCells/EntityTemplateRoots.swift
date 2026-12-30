// SPDX-License-Identifier: Apache-2.0
// SPDX-FileCopyrightText: Copyright (c) 2026 Stiftelsen Digipomps and HAVEN contributors

import Foundation

/// Roots that an entity template opens in EntityAnchor.
///
/// EntityData is dynamic (Kjetil 2026-11-17): system keypaths are fixed, and anything
/// below an open root can be written without being registered first. Until 2026-11-21
/// the anchors only opened `person`, `proofs`, `relations` and `identityLinks`; any
/// other root answered `notFound`. A template opens its roots here, so an entity that
/// is a conference or an organizer can hold its own data.
///
/// Source: CellProtocolDocuments `Book/conference_entity_template_v0.json`
/// (Kjetil chose «Malen åpner røtter i EntityAnchor» 2026-11-21).
public enum EntityTemplateRoots {
    public struct Template: Equatable, Sendable {
        public let ref: String
        public let version: String
        public let roots: [String]
    }

    /// Conference template v0. `conference` is the participant's own slice,
    /// keyed per conference entity; the others belong to the conference or
    /// organizer entity itself.
    public static let conferenceV0 = Template(
        ref: "8d3e2a61-6b1f-4c1e-9f5e-2c0b7a4d0001",
        version: "0.1.0",
        roots: [
            "event", "project", "template", "conference", "groups",
            "surfaces", "flows", "messaging", "assistance", "matching", "incentives",
        ]
    )

    public static let templates: [Template] = [conferenceV0]

    /// Every root an anchor opens on behalf of a template, without duplicates,
    /// in a stable order.
    public static var openedRoots: [String] {
        var seen = Set<String>()
        return templates.flatMap(\.roots).filter { seen.insert($0).inserted }
    }

    /// Roots every entity has for itself, outside `person`.
    ///
    /// `memory` holds what the owner has told an assistant (where the owner is, where
    /// things are). It is not under `person`, because an Agreement on `person` reads
    /// everything below it. Three rules differ from a template root:
    /// - the root is not in `agreementTemplate`, so no agreement made from it opens the root;
    /// - direct `set` is refused, because it publishes the value on the entity's flow;
    ///   the owner writes with batchPersist, which leaves a trace without the value;
    /// - a batch with a signed commit is refused, because the authority journal keeps
    ///   every committed value and cannot forget one.
    ///
    /// `participants` is the owner's participant register (name, e-mail, role, group per
    /// imported person). E-mail must be deletable, so it cannot sit in the signed journal
    /// behind `relations.validatedContacts`. Keys below it are hashed relation IDs, because
    /// the change trace records keypaths.
    ///
    /// PDD chat-opplysninger-til-entitet 2026-12-24 (Kjetil approved G2 2026-12-25);
    /// `participants`: PDD bokprosjekt-deltakercelle (G2 2026-12-13).
    public static let ownerPrivateRoots: [String] = ["memory", "participants"]

    /// True when the first segment of `keypath` is an owner-private root, however the
    /// rest is written (`memory`, `memory.chat`, `memory[0]`).
    public static func isOwnerPrivate(_ keypath: String) -> Bool {
        let trimmed = keypath.trimmingCharacters(in: .whitespacesAndNewlines).drop(while: { $0 == "." })
        let first = trimmed.prefix(while: { $0 != "." && $0 != "[" })
        return ownerPrivateRoots.contains(first.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Fails when a signed commit would put an owner-private value in the journal.
    public static func rejectJournaledOwnerPrivateData(_ envelope: EntityBatchPersistEnvelope) throws {
        guard envelope.commitRequest != nil else { return }
        if let mutation = envelope.mutations.first(where: { isOwnerPrivate($0.keypath) }) {
            throw EntityOwnerPrivateRootError.journalCannotForget(mutation.keypath)
        }
    }

    /// Roots the anchors already handle themselves. A template must not reopen them.
    public static let anchorOwnedRoots: Set<String> = [
        "person", "purposes", "relations", "proofs", "agreements", "signedAgreementEntity",
        "entityRepresentation", "dataInventory", "chronicle", "trace", "identityLinks",
        "entityAuthority", "entityContactSchema", "entityRelationSchema", "reloadStorage",
        "bindings", "scaffoldPresence", "memory",
    ]
}

public enum EntityOwnerPrivateRootError: Error, Equatable, LocalizedError {
    case directWriteNotAllowed(String)
    case journalCannotForget(String)

    public var errorDescription: String? {
        switch self {
        case .directWriteNotAllowed(let keypath):
            return "owner_private_direct_write_not_allowed: \(keypath) is only written through batchPersist"
        case .journalCannotForget(let keypath):
            return "owner_private_not_in_journal: \(keypath) must be written without a signed commit, so that it can be deleted"
        }
    }
}
