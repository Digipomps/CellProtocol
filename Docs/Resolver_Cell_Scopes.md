# Resolver cell scopes

`CellResolver` decides alone when a Cell is created and when an existing one is
returned. A host registers a resolve with `addCellResolve(name:cellScope:persistency:identityDomain:type:)`;
after that it only asks for `cell:///<name>` or `cell:///<uuid>`.

| `CellUsageScope` | One instance per | Named resolve returns |
|---|---|---|
| `template` | resolve | always a new instance. Reach it later by its UUID. |
| `scaffoldUnique` | scaffold (host) | the instance in memory, else the stored one, else a new one. |
| `identityUnique` | proven identity | the requester's instance in memory, else its stored one, else a new one. |
| `entityUnique` | entity | as `identityUnique`, keyed on the entity's owner. The owner opens it, and so does an identity with an active, verified `same_entity` link to the owner for the resolve's domain that also proves its own key. A link never creates the instance. |

`identityUnique` never opens for a linked identity. `entityUnique` is the scope
to use where the whole entity is one unit (Kjetil, 2026-12-08).

## Persistent owner-bound Cells

For `identityUnique` and `entityUnique` resolves with `persistency: .persistant`:

- The resolver keeps the mapping identity → name → Cell UUID itself, in memory and
  in `OwnerBoundCellRegister.json` under `CellBase.documentRootPath` (mode 0600).
  It is read at the first owner-bound lookup after a start. A host restore through
  `restoreIdentityNamedCellsFillingGaps`, `replaceIdentityNamedCells` or
  `setIdentityNamedCells` still works, but only adds to the stored register; it
  never removes a stored mapping.
- A new Cell is written to storage before it is registered. If the write fails,
  or the register cannot be written, the resolve fails and nothing is recorded.
- If a mapping exists and the stored Cell file is missing, the resolve fails with
  `CellSetupError.persistedCellUnavailable`. If the stored Cell has another owner,
  it fails with `CellSetupError.ownerAuthorityUnavailable`. In both cases the
  mapping is kept for repair, and **no new, empty Cell is created beside it**.
- If the register file exists but cannot be read, new persistent owner-bound
  Cells are refused and the file is left untouched.
- A Cell whose write fails before it is unloaded stays in memory until the next
  memory deadline.

Non-persistent (`ephemeral`) owner-bound resolves keep the earlier behaviour: when
the instance is gone from memory, the next resolve creates a new one.

## entityUnique after a restart

Link records are restored from the owner's EntityAnchor. Before a requester with
no instance of its own and no loaded links is treated as an entity of its own,
the resolver loads the link records of every owner that holds an instance under
that name (once per owner and process). A linked agent asking by name after a
restart therefore gets the entity's instance, not a new one. An owner whose
EntityAnchor cannot be found is not searched again in that process.
