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

## Persistent shared Cells

For `scaffoldUnique` resolves with `persistency: .persistant` a name and the Cell
stored under it are kept together:

- The resolver keeps name → Cell UUID itself, in memory and in
  `SharedCellRegister.json` under `CellBase.documentRootPath` (mode 0600).
- Creating a shared Cell is one operation: data on disk, name on disk, then
  visible to requesters. If a step fails, the resolve fails and nothing is left.
- If the name is known and the stored Cell is missing or unreadable, the resolve
  fails with `CellSetupError.persistedCellUnavailable`. **No new, empty Cell is
  created beside it**, and the name is kept for repair.
- The Identity that is `owner` in the Cell is ground truth. The resolve's
  identity domain is used only to find the owner of a Cell that is about to be
  created for the first time. The host provisions that Identity; the resolver
  never creates one.
- A host table given to `setNamedCells` adds names. It cannot remove or move a
  name that has a stored Cell, and neither can `registerNamedEmitCell`.
  `unregisterEmitCell` takes a Cell out of memory, not out of the register.
- If the register exists but cannot be read, new persistent shared Cells are
  refused and the file is left untouched. A host with stored data also calls
  `requireSharedCellRegister(true)` at start, so that a *missing* register is an
  error too. `provisionSharedCellRegister()` creates it, once, when the scaffold
  is provisioned.
- `removeSharedCellName(_:requester:)` is the only way to remove a name. The
  Cell's owner or the scaffold owner (`setScaffoldOwner`) must prove their key.
  The stored data is kept. With a scaffold owner set, only that owner may call
  `setNamedCells`.
- When a Cell's data is deleted because its own lifetime ran out, its names are
  released with it.

A UUID is an address, not a name, and does not enter the name table.
`ephemeral` shared Cells are recreated as before and never recorded.

## entityUnique after a restart

Link records are restored from the owner's EntityAnchor. Before a requester with
no instance of its own and no loaded links is treated as an entity of its own,
the resolver loads the link records of every owner that holds an instance under
that name (once per owner and process). A linked agent asking by name after a
restart therefore gets the entity's instance, not a new one. An owner whose
EntityAnchor cannot be found is not searched again in that process.
